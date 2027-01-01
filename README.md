# Weft

Weft is a Linux deployment and task orchestration tool written in Zig. A single static binary implements the CLI client, the remote daemon, and the process supervisor.

## Architecture Overview

- **Direct Linux supervision**: Tasks run under a built-in supervisor rather than a container daemon (Docker, Podman). Isolation is configured per host (`kvm`, `lxc`, `vz`) using Linux namespaces (`mount`, `pid`, `net`, `uts`, `ipc`, `cgroup`), `pivot_root`, and cgroups v2, degrading gracefully on restricted kernels such as unprivileged LXC, OpenVZ, or Google Colab.
- **Daemonless Nix provisioning**: Pipeline and developer environments pull binary closures directly from `cache.nixos.org` into `/var/lib/weft/nix/store/` without requiring NixOS or a `nix-daemon` on the target host.
- **Pluggable transports**: Remotes communicate over direct TCP, local stdio proxy scripts (`!<script>`), or dynamic address-provider scripts (`~<script>`).
- **Authenticated & multiplexed wire protocol**: Client-to-daemon connections use a single transcript-bound Ed25519 + X25519 handshake per remote, deriving separate directional XChaCha20-Poly1305 keys via HKDF-SHA256 and multiplexing concurrent RPCs, transfers, and live stats over credit-controlled `Warp` zockets with authenticated chunk AAD/EOF framing and per-request type-hash verification.

**Contents:**
[Quick Start](#quick-start) · [1. Installation](#1-installation) · [2. Deployments & Execution Model](#2-deployments-and-execution-model) · [3. Writing Pipeline Scripts](#3-writing-pipeline-scripts) · [4. CLI Reference](#4-cli-reference) · [5. Supervised Commands](#5-supervised-commands-weft-supervised) · [6. Project Configuration](#6-project-configuration-weftweftzon) · [7. Daemon & Supervisor Internals](#7-daemon-and-supervisor-internals) · [8. Plugins](#8-plugins) · [9. GitHub Actions](#9-github-actions)

---

## Quick Start

```bash
# 1. Install the daemon locally
sudo weft daemon install kvm-large
# on cgroup hybrid targets like void linux and alpine:
sudo weft daemon install kvm-large --setup-cgroups


# 2. Register yourself as user $USER with 'sudo' permissions.
# `weft daemon client -h` for more information about permissions

sudo weft daemon client add "$USER" $(weft key pub) sudo

# 3. Create a project and initialize Weft files
mkdir myapp && cd myapp
weft init
```

`weft init` creates:
- `weft/weft.zon`: The weft configuration
- `weft/.gitignore`: gitignore file for `weft/do` and `weft/cache`
- `weft/do/`: deployment state and artifacts
- `weft/cache/`: Caches pulled from remotes

Edit `weft/weft.zon`:

```zig
.{
    .workspace = "com.example.myapp",
    .remotes = .{
        .local = .{ .groups = "local" },
    },
    .pipelines = .{
        .build = .{
            .in = .{"@src"},
            .env = .{
                .pkgs = .{"qkydg77xf2s395md9fq0a6djjpq7fzh4-bun-1.4.2"},
            },
        },
    },
}
```

Create the pipeline script `weft/build` (scripts can have any extension or no extension — Weft resolves `weft/<name>` or `weft/<name>.*` — and must start with a `#!` shebang):

```sh
#!/bin/sh
set -eu
bun build src/index.ts --outdir "$OUT/build"
```

Validate, run, and optionally reuse the exact same Nix packages in a local dev shell:

```bash
# 3. Validate configuration, scripts, and dependencies
weft check

# 4. Run the build pipeline (harvested output lands in weft/do/<deployment>/build/)
weft do build

# 5. Open a local shell with the same Nix packages and env vars as the build pipeline
weft env build
```

---

## 1. Installation

### Prebuilt Binary

Prebuilt static binaries are published for Linux `x86_64` and `aarch64`:

```bash
curl -fsSL "https://github.com/ken-morel/weft/releases/download/nightly/weft-linux-$(uname -m).tar.gz" | sudo tar -xz -C /usr/local/bin
sudo chmod +x /usr/local/bin/weft
```

For the latest stable release, replace `download/nightly` with `latest/download`.

### Building from Source

Requires Zig `0.18.0-dev` (master):

```bash
zig build -Doptimize=ReleaseSafe
```

The binary is output to `zig-out/bin/weft`.

---

## 2. Deployments and Execution Model

A **deployment** is a tracked, reproducible run of one or more pipeline targets orchestrated by `weft do`.

### Deployment IDs and State

- Every `weft do` creates a new deployment with an 8-character lowercase Crockford Base32 ID (30-bit 250ms timestamp + 10-bit random salt, e.g. `1fx00zqy`), which sorts chronologically.
- State is persisted in `weft/do/<deployment>/deployment.zon`, tracking the targets, uploaded sources, completed pipelines, produced artifacts (and which remote holds each), and any failed steps with remaining retries.
- Packaged source snapshots are saved under `weft/do/<deployment>/@<source>/`, and outputs produced by top-level targets are automatically pulled back into `weft/do/<deployment>/<output>/`.
- Commands that accept a `[deployment]` argument (`resume`, `task`, `artifact`) default to the **latest** deployment, and also accept any unique suffix of at least 2 characters (e.g. `zqy` for `1fx00zqy`).

### Target Syntax and Sticky Modes

Targets passed to `weft do` have the form:

```text
[mode:][remote.]pipeline
```

- **Default remote**: Omitting `<remote>.` targets `local`.
- **Default and sticky mode**: Omitting `<mode>:` on the first target defaults to `default`. Subsequent targets without an explicit `<mode>:` **inherit the mode of the preceding target**:
  ```bash
  # Runs both db.migrate and db.server in 'prod' mode
  weft do prod:db.migrate db.server

  # Runs build in 'default' mode, then deploy and smoke_test in 'prod' mode
  weft do build - prod:srv.deploy srv.smoke_test
  ```

### Dependency Resolution and Cross-Remote Artifacts

When scheduling a target `<remote>.<pipeline>`, Weft walks its `.in` list recursively:

1. **Source inputs (`@<source>`)** are snapshotted once on the client (respecting `.gitignore`, `.weftignore`, `.ignore` and glob patterns in the source definition), uploaded to the remote that needs them, and extracted directly into the task's working directory.
2. **Artifact inputs (`<artifact>`)** resolve to the pipeline whose `.out` (or implicit pipeline name) produces `<artifact>`.
   - If that producer has not run yet in this deployment, Weft schedules it automatically on the consumer's target remote (checking `.on` group constraints).
   - If that producer already ran in an earlier stage on a **different** remote (for example, built on `builder` and consumed on `prod`), Weft automatically transfers the artifact between remotes before spawning the consumer.
3. **Virtual grouping targets (`.run = .nothing`)** spawn no remote process; they simply require all upstream pipelines listed in their `.in` to complete.

### Parallel Execution

Weft maximizes concurrency automatically:

- **Independent targets in the same stage** run in parallel across one or more remotes.
  ```bash
  # Runs web_build and api_build concurrently on local
  weft do web_build api_build

  # Runs web_build on local and api_build on builder concurrently
  weft do web_build builder.api_build
  ```
- **Independent dependency branches** of a target also run in parallel. If `deploy` depends on both `web_build` and `api_build`, both builds run concurrently; `deploy` starts as soon as both finish.

### Stage Barriers (`-`)

A standalone `-` token between targets inserts an **execution barrier** separating stages. Every target (and all of its upstream dependencies) before `-` must complete before **any** target after `-` is scheduled.

```bash
# Stage 1: build web and api in parallel on 'builder'
# Stage 2: run database migrations on 'prod'
# Stage 3: start web and api services in parallel on 'prod'
weft do builder.web_build builder.api_build - prod:prod.migrate - prod.web_serve prod.api_serve
```

Common uses for `-`:
- **Ordered rollouts**: Run schema migrations (`migrate`) before restarting application servers (`serve`), or run smoke tests after services enter `.serving`.
- **Phased multi-host deploys**: Deploy to a canary host before rolling out to the rest of the fleet (`weft do canary.deploy - eu1.deploy eu2.deploy`).

### Services in Deployments

Pipelines with a `.service` block are long-running processes:

- When a service becomes ready (via `.ready = .{ .after = N }` or an explicit `weft supervised ready` call), its status transitions from `.running` to `.serving` and its outputs are harvested.
- By default, `weft do` treats a `.serving` service as complete for deployment purposes, unblocking any downstream stages after `-` and exiting once all targets finish.
- Pass `--follow` (`weft do prod.api_serve --follow`) to keep streaming logs and remain attached until the service exits.

### Retries and Resuming

- If a step fails (non-zero exit code or error), Weft decrements its `retries` counter (default `10`) and retries it automatically during `weft do`.
- If a deployment fails after exhausting retries or is interrupted (e.g. `Ctrl+C` or network drop), run `weft resume [deployment]`. Weft reloads `deployment.zon`, skips every step already marked `done`, and continues executing pending or failed steps using the current `weft/weft.zon`.

---

## 3. Writing Pipeline Scripts

Each pipeline executes an entry script inside an isolated working directory on the target remote.

### Script Discovery and Format

- By default (`.run = null`), Weft looks for `weft/<pipeline>` or `weft/<pipeline>.*` — scripts can have **any extension or no extension at all** (e.g. `weft/build`, `weft/build.sh`, `weft/migrate.py`, `weft/bundle.ts`).
- You can point to a different file with `.run = .{ .file = "shared_build" }` or embed a script inline with `.run = .{ .script = "..." }` **with a 16 KiB limit**.
- Every script **must begin with a `#!` shebang** (for example `#!/bin/sh`, `#!/usr/bin/env bash`, or `#!/usr/bin/env bun`). The supervisor executes it directly via `execve`.

### Working Directory, Inputs, and Outputs

When a task starts:
- The working directory (`$PWD`) contains all extracted `@<source>` snapshots listed in `.in` and any persistent `.keep` cache directories mounted at their configured relative paths.
- Upstream artifact inputs listed in `.in` are mounted **read-only** at `$IN/<artifact>/`.
- Pre-created writable output directories exist at `$OUT/<output>/` for every declared output (defaulting to `$OUT/<pipeline_name>/`). Any files written there are harvested when the script exits `0` (or when a `.service` transitions to `.serving`).

### Built-in Task Environment Variables

| Variable | Description |
| :--- | :--- |
| `IN` | Directory containing read-only input artifacts (`/in` when mount-isolated) |
| `OUT` | Directory for staged output artifacts (`/out` when mount-isolated) |
| `PATH` | `/nix/store/<pkg>/bin` entries from `.env.pkgs` and explicit or plugin-supplied entries from `.env.paths` prepended ahead of standard paths |
| `HOME`, `USER`, `LOGNAME` | Persistent workspace home directory and workspace user (`weft-<workspace>`) |
| `TMPDIR` | Per-task temporary directory (`/tmp`) |
| `WEFT_WORKSPACE` | Workspace name from `weft/weft.zon` |
| `WEFT_PIPELINE` | Current pipeline name |
| `WEFT_DEPLOYMENT` | Current 8-character deployment ID |
| `WEFT_MODE` | Active execution mode (e.g. `default`, `prod`) |
| `WEFT_VERSION` | Weft binary version string |
| `WEFT_SUPERVISOR_SOCK` | UNIX socket path used by `weft supervised` commands (`/run/weft/supervisor.sock` when mount-isolated) |

All resolved `.env.vars` entries are exported alongside these built-ins.

### Example: Build Script (`weft/api_build` or `weft/api_build.sh`)

```sh
#!/bin/sh
set -eu
cargo build --release
cp target/release/api "$OUT/api_build/api"
```

### Example: Service Script (`weft/api_serve` or `weft/api_serve.sh`)

```sh
#!/bin/sh
set -eu
"$IN/api_build/api" --port "$PORT" &
API_PID=$!

# Wait until the HTTP health endpoint responds, then notify the supervisor
until curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; do
    kill -0 "$API_PID" 2>/dev/null || exit 1
    sleep 0.2
done

weft supervised ready
wait "$API_PID"
```

---

## 4. CLI Reference

Commands accept arguments positionally or as named flags (`-<field> <value>`), with `--` terminating flag parsing. Commands with terminal UIs automatically switch to plain append-only logs when `stdout` is not a TTY. Run `weft help` or `weft <command> --help` for built-in usage details.

---

### `weft init`

Initializes a new Weft project in the current working directory.

```bash
weft init
```

Creates (without overwriting existing files):
- `weft/weft.zon` — starter configuration using the current directory name as `.workspace` and a `local` remote
- `weft/.gitignore` — ignores `do` and `cache`
- `weft/do/` and `weft/cache/` — local deployment and cache directories

---

### `weft check`

Validates `weft/weft.zon` without executing any tasks.

```bash
weft check
```

Verifies:
- Workspace, pipeline, mode, environment, and remote identifiers
- All `.in` artifact producers and `@<source>` references exist
- No dependency cycles or duplicate output artifact names across pipelines
- Remote `.on` group constraints and referenced script files exist
- Required environment variables (`.vars` entries set to `null`) resolve from `.env` files or parent environments

---

### `weft do`

Runs one or more pipeline targets in a new deployment.

```bash
weft do {[mode:][remote.]pipeline | - ...} [--follow]
```

- `targets`: One or more `[mode:][remote.]pipeline` targets, optionally separated into sequential stages by standalone `-` tokens.
- `--follow`: Keep streaming logs and stay attached to `.service` tasks after they enter `.serving`.

**Examples:**

```bash
# Run a single pipeline on 'local' in 'default' mode
weft do build

# Run two independent pipelines in parallel
weft do web_build api_build

# Build in stage 1, then migrate and serve in 'prod' mode in stages 2 and 3
weft do builder.api_build - prod:prod.migrate - prod.api_serve

# Start a local dev service and keep tailing its logs
weft do dev_server --follow
```

---

### `weft resume`

Resumes an interrupted or failed deployment from `weft/do/`.

```bash
weft resume [deployment]
```

- `deployment`: Full 8-character deployment ID or a unique suffix (minimum 2 characters). Defaults to the latest deployment in `weft/do/`.

Completed steps recorded in `deployment.zon` are skipped; pending and failed steps are retried using the current `weft/weft.zon`.

**Examples:**

```bash
# Resume the most recent deployment
weft resume

# Resume a specific deployment by its last 3 characters
weft resume zqy
```

---

### `weft env`

Runs a local shell or command inside the resolved Nix package and environment variable context of one or more pipelines or `.environments` entries.

```bash
weft env [mode:]name[,name...] [-- cmds...]
```

- `env`: Comma-separated list of pipeline or environment names (matching `.pipelines` first, then `.environments`), optionally prefixed with `<mode>:`.
- `cmds`: Command and arguments to execute (pass after `--` if the command takes flags). Defaults to `$SHELL` when omitted.

**How it reuses your local daemon's packages:**
- `weft env` checks whether each resolved Nix package already exists under `/nix/store/<pkg>`.
- If any packages are missing, it asks the `local` daemon to download and unpack them into `/var/lib/weft/nix/store/` (shared with `/nix/store/`).
- Because both `weft env` and your local daemon's pipelines share the exact same unpacked Nix store, you can run local tooling (`cargo`, `bun`, `psql`, `zig`, etc.) with the **exact same pinned package versions** your pipelines use—without installing Nix, duplicating packages, or drifting from CI/production environments.
- Multiple comma-separated entries are merged left-to-right: packages are deduplicated and later `.vars` override earlier ones.
- Prepends `/var/lib/weft/nix/store/<pkg>/bin` to `PATH` and exports `WEFT_ENV`, `WEFT_MODE`, `WEFT_WORKSPACE`, and `WEFT_VERSION` in your current working directory.

**Examples:**

```bash
# Open an interactive shell with the 'web_build' pipeline's packages and env vars
weft env web_build

# Run a single command using the 'bun' environment (note '--' before command flags)
weft env bun -- bun test --watch

# Combine a pipeline's environment with an extra database tool environment
weft env api_build,db_tools -- psql "$DATABASE_URL" -c '\dt'

# Evaluate mode-scoped packages and variables for 'prod'
weft env prod:api_serve -- env
```

---

### `weft task`

Inspects, spawns, terminates, or monitors individual tasks on a remote daemon.

- `weft task spawn {[mode:][remote.]pipeline} [deployment] [--follow]`
  Spawns a single pipeline inside an existing deployment (defaulting to latest) without scheduling upstream dependencies. Required input artifacts must already exist in that deployment.
- `weft task kill {[remote.]pipeline} [deployment] [-workspace <name>]`
  Sends a termination request to the supervisor for the specified task.
- `weft task logs {[remote.]pipeline} [deployment] [-workspace <name>] [-from <offset>] [--no-follow]`
  Streams combined `stdout`/`stderr` starting at byte `<offset>` (default `0`). Follows active tasks by default (`-follow` defaults to `true`; pass `--no-follow` to drain existing logs and exit). On interactive TTYs, prints a styled header/footer; when piped, emits pure raw log bytes to `stdout`.
- `weft task monitor {[remote.]pipeline} [deployment] [-workspace <name>] [-samples <n>] [-interval <duration>] [--raw]`
  Displays live CPU, memory, and status graphs for a single task alongside daemon version, world UUID, mode, uptime, and timeout metadata (default interval `1s`; accepts durations like `500ms`, `2s`). Pass `--raw` to emit raw `zoto` poll responses to `stdout`.
  A possible application is to stream raw weft task monitor stats to `weft zoto decode --json`.

When `deployment` is omitted for `kill`, `logs`, or `monitor`, Weft searches `weft/do/` newest-first for the most recent deployment containing that pipeline. `kill`, `logs`, and `monitor` can also be run from **outside** a project directory (or against CI-triggered deployments not present in local `weft/do/`) by passing a full 8-character deployment ID and `-workspace <name>`.

**Examples:**

```bash
# Tail logs of the latest deployment's 'api_serve' task on 'prod'
weft task logs prod.api_serve

# Dump existing logs and exit without following
weft task logs prod.api_serve --no-follow | tail -n 50

# Re-run only 'migrate' inside an existing deployment without rebuilding upstream steps
weft task spawn prod:prod.migrate 1fx00zqy

# Stop a running service from outside the project directory
weft task kill prod.api_serve 1fx00zqy -workspace myapp

# Stream live task metrics as JSON
weft task monitor api_build -samples 10 --raw | weft zoto decode --json
```

---

### `weft artifact`

Transfers or inspects deployment artifacts stored under `weft/do/<deployment>/<name>/`.

- `weft artifact pull <name> [remote] [deployment]`
  Downloads artifact `<name>` from `<remote>` (default `local`) into `weft/do/<deployment>/<name>/`.
- `weft artifact push <name> [remote] [deployment]`
  Uploads artifact or source `<name>` from `weft/do/<deployment>/<name>/` to `<remote>` (default `local`).
- `weft artifact register <name> [remote] [deployment]`
  Records `<remote>` (default `local`) as holding `<name>` in `deployment.zon` without transferring files, and prints its local path to `stdout`.
- `weft artifact path <name> [deployment]`
  Prints the local filesystem path `weft/do/<deployment>/<name>` to `stdout`.

**Examples:**

```bash
# Pull an intermediate build artifact from 'builder' for local inspection
weft artifact pull api_build builder

# Push a manually prepared artifact directory into the latest deployment on 'prod'
DIR="$(weft artifact path bundle)"
mkdir -p "$DIR" && cp dist.tar.gz "$DIR/"
weft artifact push bundle prod
```

---

### `weft cache`

Transfers persistent workspace caches (`.keep` directories) between remote daemons and local `weft/cache/<remote>/<cache>/`.

- `weft cache pull {remote[.cache]}`
  Pulls a single cache (`remote.cache`) or all caches referenced by `.keep` entries in `weft/weft.zon` (`remote`).
- `weft cache push {src_remote[.src_cache]} [dst_remote[.dst_cache]]`
  Pushes one or more local caches from `weft/cache/` to a remote:
  - `a.foo` — pushes `weft/cache/a/foo` to remote `a` as `foo`
  - `a` — pushes all caches under `weft/cache/a/` to remote `a`
  - `a.foo b` or `a.foo b.foo` — pushes `weft/cache/a/foo` to remote `b` as `foo`
  - `a.foo b.bar` — pushes `weft/cache/a/foo` to remote `b` renamed as `bar`
  - `a b` — pushes all caches under `weft/cache/a/` to remote `b`
- `weft cache path {remote[.cache]}`
  Prints `weft/cache/<remote>[/<cache>]` to `stdout`.

**Examples:**

```bash
# Seed a new remote 'staging' with the Cargo target cache from 'local'
weft cache pull local.backend_target
weft cache push local.backend_target staging

# Inspect where a pulled cache lives on disk
ls "$(weft cache path local.backend_target)"
```

---

### `weft remote`

Manages and monitors remote Weft hosts over SSH and the Weft wire protocol.

- `weft remote install {[user@]{ssh_alias|domain|ip}[:port]} [extra...]`
  Copies the local `weft` binary to `/usr/local/bin/weft` on the target host via `scp`/`ssh`, runs `weft daemon install [extra...]` remotely. `user@` defaults to `root@`.
  Notice, for alpine linux and void linux machines for example, which use cgroup hybrid, you will have to pass `--setup-cgroups` e.g `weft remote install user@host -v nightly -- kvm-small --setup-cgroups`
- `weft remote monitor [remote] [-samples <n>] [-from <timestamp>] [--raw]`
  Streams live and historical host CPU, memory, swap, disk usage, disk I/O, network throughput, daemon version/world, and per-task metadata (mode, uptime, timeout, world, RAM, PIDs, CPU) from a remote daemon (requires `monitor` or `sudo` daemon permission).
  - `remote`: Remote name from `weft/weft.zon` / `client.zon`, or a direct `host:port` / `ip:port` address (defaults to `local`).
  - `-from`: History start point: `now` (default), `earliest`, `-<duration>` (e.g. `-30m`, `-1h30m`, `-2d`), `@<unix_secs>`, or ISO-8601 date/time (`YYYY-MM-DD`, `YYYY-MM-DDTHH:MM:SS[Z]`).
  - `--raw`: Emits raw `zoto` stat frames to `stdout` instead of rendering the TUI.

**Examples:**

```bash
# Provision a fresh VPS with Weft using the kvm-small profile
weft remote install root@195.201.10.42 kvm-small
ssh root@195.201.10.42 weft daemon client add $USER $(weft key pub)

# Watch live host metrics for the last 15 minutes on 'prod'
weft remote monitor prod -from -15m

# Export 5 raw metric snapshots as JSON
weft remote monitor prod -samples 5 --raw | weft zoto decode --json
```

---

### `weft daemon`

Installs, runs, reloads, and administers the **local** Weft daemon on a host (requires root).

#### `weft daemon install [template] [--setup-cgroups]`

Installs the running `weft` binary to `/usr/local/bin/weft`, writes `/etc/weft/weft.zon`, hardlinks host coreutils into `/var/lib/weft/bin/`, registers the invoking user's client key as `sudo`, and configures and starts the service under `systemd`, `runit`, `openrc`, or a detached background process (`none`).

- `template`: Hyphen-separated combination of an isolation profile (`kvm`, `lxc`, `vz`), a scale profile (`atomic`, `tiny`, `small`, `large`), and/or a TCP port number (e.g. `kvm-small`, `lxc-large-9338`, `vz-tiny`).
- `--setup-cgroups`: When the selected isolation profile enables `isolate.cgroups` (such as the default `kvm` profile) and cgroups v2 is not yet mounted at `/sys/fs/cgroup`, automatically configures and mounts unified cgroups v2 (on OpenRC/Alpine: sets `rc_cgroup_mode="unified"` in `/etc/rc.conf`, enables `cgroups` in `sysinit`, and starts `cgroups`; on other init systems: mounts `cgroup2` at `/sys/fs/cgroup`). Without this flag, `weft daemon install` exits with setup instructions if `/sys/fs/cgroup/cgroup.subtree_control` is missing.

```bash
sudo weft daemon install kvm-large
sudo weft daemon install kvm-large --setup-cgroups
sudo weft daemon install lxc-small-9400
```

#### `weft daemon run`

Runs the daemon in the foreground using `/etc/weft/weft.zon` and `/etc/weft/clients/`. Typically invoked by the host init system (`systemd`, `runit`, `openrc`) or for local debugging.

```bash
sudo weft daemon run
```

#### `weft daemon reload`

Signals the running daemon over `/run/weft/weft.pipe` to reload `/etc/weft/weft.zon` and `/etc/weft/clients/` without restarting active tasks.

```bash
sudo weft daemon reload
```

#### `weft daemon client <subcommand>`

Manages authorized clients stored as directories under `/etc/weft/clients/<name>/` and automatically reloads the running daemon. (See [Client Authorization](#client-authorization-etcweftclients) for the full list of permissions, templates, and pattern rules.)

- `weft daemon client add <name> <key> [daemon_perms] [pattern=perms ...]`
  Registers a new client with a 64-character hex Ed25519 public key, daemon permissions (default `none`), and zero or more `<pattern>=<perms>` workspace rules.
- `weft daemon client update <id> [pattern=perms ...] [-daemon <spec>] [-name <new_name>] [-key <new_key>]`
  Updates an existing client identified by `name=<name>` or `key=<64hex>`. Supports `+` and `-` modifiers against current permissions (e.g. `-daemon +monitor`, `myapp=+task_kill`). Pass `<pattern>=` with an empty value to remove a workspace pattern.
- `weft daemon client path <id>`
  Prints `/etc/weft/clients/<name>` for `name=<name>` or `key=<64hex>`.

**Examples:**

```bash
# Add a full administrator
sudo weft daemon client add john <64hex_pubkey> sudo

# Add a scoped CI client for workspace 'myapp'
sudo weft daemon client add ci <64hex_pubkey> none myapp=deploy

# Both grant host monitoring and remove task_kill on 'myapp' for an existing client
#                              < id >     <   [daemon]   >  <[workspaces...]>
sudo weft daemon client update name=ci    +monitor          myapp=-task_kill
sudo weft daemon client update name=ci    -daemon +monitor  myapp=-task_kill
sudo weft daemon client update key=<hex>  -daemon +monitor  myapp=-task_kill

# Remove a workspace pattern from a client
sudo weft daemon client update name=ci old_app=

# Rename a client or rotate its key
sudo weft daemon client update name=ci -key <new_64hex_pubkey>

# List permissions

ls "$(weft daemon client path name=john)/daemon"
ls "$(weft daemon client path name=john)/<workspace>"


# Manual filesystem edits (run `sudo weft daemon reload` afterwards)
sudo rm -r "$(weft daemon client path name=john)"                  # delete client
sudo rm -r "$(weft daemon client path name=john)/daemon"           # clear daemon permissions
sudo rm "$(weft daemon client path name=john)/myapp/task_kill"     # remove one permission
sudo touch "$(weft daemon client path name=john)/myapp/task_spawn" # add one permission
sudo weft daemon reload
```

---

### `weft plugin`

Runs, installs, or manages built-in Weft plugins on a daemon host.

- `weft plugin <name> install` *(requires root)* — Creates `/var/lib/weft/plugin/builtin.<name>/run` launching `weft plugin <name> run` via the daemon's active world binary. To remove a plugin, delete `/var/lib/weft/plugin/builtin.<name>` and restart the daemon.
- `weft plugin <name> run` — Runs the plugin process over `stdin`/`stdout` (invoked automatically by the daemon's `PluginManager`).

Individual plugins may also expose plugin-specific subcommands under `weft plugin <name> <subcommand>` (for example, `weft plugin port state`). Run `weft help plugin` or `weft help plugin <name>` for details.

```bash
# Install the built-in 'port' plugin on a daemon host
sudo weft plugin port install

# Inspect saved allocations, bindings, and proxies for the 'port' plugin
sudo weft plugin port state
```

---

### `weft nix`

Searches and inspects Nix binary packages for use in `.env.pkgs`.

- `weft nix search <query>` — Searches the Devbox Nix package index for matching packages.
- `weft nix query <name>` — Lists available versions, platforms, and exact store path identifiers (`<hash>-<name>-<version>`) for a package.
- `weft nix info <pkg>` — Fetches `.narinfo` metadata for `<pkg>` (full `<hash>-<name>` or 32-character store hash) from `cache.nixos.org` and prints it as YAML.

**Examples:**

```bash
weft nix search bun
weft nix query bun
weft nix info qkydg77xf2s395md9fq0a6djjpq7fzh4-bun-1.4.2
```

---

### `weft zoto`

Inspects, encodes, and edits `zoto` binary files and streams (used internally by Weft for task specs, status files, and raw monitor streams) via ZOTON text or NDJSON.

- `weft zoto decode [file] [out] [--json]` — Decodes one or more consecutive `zoto` binary objects (`file` and `out` default to `-` for `stdin`/`stdout`) into ZOTON with leading `// zoto:` / `// header:` comments, or newline-delimited JSON with `--json`.
- `weft zoto encode [file] [out] [-type <name>] [-header <bool>]` — Encodes ZOTON text into `zoto` binary.
- `weft zoto edit [file]` — Decodes a `zoto` file to a temporary `.zon` file, opens `$VISUAL`/`$EDITOR` (falling back to `vi`), and atomically re-encodes on exit. Passing `-` reads from `stdin`, attaches the editor to `/dev/tty`, and writes the edited binary to `stdout`.

**Examples:**

```bash
# Inspect a raw monitor stream as JSON
weft remote monitor -samples 1 --raw | weft zoto decode --json

# Inspect a task's stored spec on a daemon host
sudo weft zoto decode /var/lib/weft/workspace/myapp/task/build/1fx00zqy/spec
```

---

### `weft key`

Inspects and generates Ed25519 client keys (`~/.config/weft/key`).

- `weft key pub [path]` — Prints the 64-character hex Ed25519 public key of the local client, or derives it from a 32-byte seed file at `path` (`-` reads from `stdin`).
- `weft key priv [path]` — Prints the hex Ed25519 private key (64-byte secret key) of the local client, or derives it from the file at `path` containing raw bytes for the Ed25519 seed (`-` for `stdin`).
- `weft key gen` — Generates a new random Ed25519 seed and prints it as raw bytes.

**Examples:**

```bash
# Print your local public key to share with a daemon admin
weft key pub

# Generate a dedicated CI seed key and inspect its public key
weft key gen > ci.seed
weft key pub ci.seed
```

---

### `weft version`

Prints the Weft build version and optimization mode (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`).

```bash
weft version
```

---

## 5. Supervised Commands (`weft supervised`)

`weft supervised` is a dedicated command group intended to be run from inside a supervised task. It communicates with the task's parent supervisor over the UNIX domain socket at `$WEFT_SUPERVISOR_SOCK` (`/run/weft/supervisor.sock` inside mount-isolated tasks).

To guarantee that supervised commands are always callable inside any pipeline script, the supervisor **always bind-mounts the active `weft` binary read-only at `/usr/local/bin/weft`**—even when host binary isolation (`isolate.bin = true` or `tune.io.isolate_host_bin = true`) is enabled.

### `weft supervised ready`

Notifies the supervisor that a `.service` task has finished initializing and is ready to serve traffic.

```sh
weft supervised ready
```

What happens when `weft supervised ready` succeeds:
1. The task transitions immediately from `.running` to `.serving`.
2. Any staged outputs in `$OUT/<output>/` are harvested immediately.
3. If `.service.siblings = .ready` is configured, deferred `.sibling` handling (such as `.kill`ing the previous deployment's instance) runs now—enabling zero-downtime service swaps where the old instance stays alive until the new instance confirms readiness.
4. Any `weft do` or `weft task spawn` client waiting on this service treats the step as ready and proceeds to downstream stages (unless `--follow` was passed).

**Behavior with `.service.ready` modes:**
- `.{ .after = N }`: Calling `weft supervised ready` transitions the service to `.serving` *early* before the `N`-second timer expires; if it is never called, the service still transitions automatically after `N` seconds.
- `.{ .within = N }`: The task **must** call `weft supervised ready` within `N` seconds; otherwise the supervisor terminates it and marks it `.failed`.

**Errors:**
- Fails with `NotSupervised` if `$WEFT_SUPERVISOR_SOCK` is not set (e.g. if run outside a supervised task).
- Rejected with `not_a_service` if called from a task whose pipeline does not have a `.service` block.

**Zero-downtime swap example (`weft/weft.zon` + `weft/api_serve`):**

```zig
.api_serve = .{
    .in = .{"api_build"},
    .service = .{
        .ready = .{ .within = 30 },
        .siblings = .ready,
    },
    .sibling = .{ .then = .kill },
},
```

```sh
#!/bin/sh
set -eu
"$IN/api_build/api" --listen "127.0.0.1:$PORT" &
PID=$!

# Wait for the new instance to pass its readiness probe
until curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; do
    kill -0 "$PID" 2>/dev/null || exit 1
    sleep 0.2
done

# Mark ready (supervisor now kills the previous deployment's api_serve sibling)
weft supervised ready
wait "$PID"
```

---

## 6. Project Configuration (`weft/weft.zon`)

A project is defined by `weft/weft.zon`, pipeline scripts in `weft/`, and optional `.env` files in the project root.

### Project Directory Layout

```text
<project>/
├── .env                    # Default environment variables (optional)
├── .env.<name>             # Scoped variables for pipeline/environment <name> (optional)
└── weft/
    ├── weft.zon            # Project configuration
    ├── .gitignore          # Ignores do/ and cache/
    ├── <pipeline>[.*]      # Pipeline scripts (e.g. .sh, .js, .py)
    ├── do/
    │   └── <deployment>/
    │       ├── deployment.zon
    │       ├── @<source>/  # Packaged source snapshots
    │       └── <artifact>/ # Pulled target output artifacts
    └── cache/
        └── <remote>/
            └── <cache>/    # Pulled workspace caches
```

### ZOTON Format

Configuration files (`weft/weft.zon`, `client.zon`, `/etc/weft/weft.zon`, and `deployment.zon`) use **ZOTON** (valid Zig Object Notation parsed by `src/util/zoton.zig`, supporting keyed maps, closed error sets, and error unions). Map keys containing special characters such as `:` (e.g. mode-prefixed `.vars` entries like `.@"prod:BASE_PATH"`) use standard ZON identifier quoting.

---

### Root Schema (`weft/weft.zon`)

```zig
struct {
    workspace: []const u8,                                        // required
    modes: []const []const u8 = &.{"default"},
    sources: Map([]const u8) = .{ .src = ".\n!/weft" },
    calls: Map(PluginCall) = .{},
    environments: Map(Env) = .{},
    pipelines: Map(Pipeline) = .{},
    remotes: Map(Remote) = .{
        .local = .{ .groups = "local" },
    },
}
```

**Example `weft/weft.zon`:**

```zig
.{
    .workspace = "acme.myapp",
    .modes = .{ "default", "prod" },
    .sources = .{
        .api = "api/",
        .web =
        \\web/
        \\!node_modules
        \\!dist
        ,
    },
    .environments = .{
        .bun = .{
            .pkgs = .{"qkydg77xf2s395md9fq0a6djjpq7fzh4-bun-1.4.2"},
        },
        .db = .{
            .vars = .{
                .DATABASE_URL = "postgresql://postgres:@127.0.0.1:5432/myapp_dev",
                .@"prod:DATABASE_URL" = null, // resolved from .env / .env.db in prod mode
            },
        },
    },
    .pipelines = .{
        .web_build = .{
            .on = .{"build"},
            .in = .{"@web"},
            .keep = .{ .web_modules = "node_modules/" },
            .env = .{ .uses = .{"bun"} },
        },
        .api_serve = .{
            .on = .{"run"},
            .in = .{ "@api", "web_build" },
            .out = .{},
            .env = .{
                .uses = .{ "bun", "db" },
                .vars = .{ .PORT = "8080" },
            },
            .service = .{
                .ready = .{ .within = 30 },
                .siblings = .ready,
            },
            .sibling = .{ .then = .kill },
            .restart = true,
        },
    },
    .remotes = .{
        .local = .{ .groups = "build run" },
        .prod = .{ .address = "195.201.10.42:9338", .groups = "run" },
    },
}
```

- **`workspace`** (required): Project identifier used by remote daemons to namespace state under `/var/lib/weft/workspace/<workspace>/` and match client authorization patterns. Consists of dot-separated segments (`seg[.seg ...]`) of ASCII alphanumeric characters or `_` (no bare `_` segment). Leading `@` is reserved for system workspaces.
- **`modes`**: Valid execution modes accepted in `<mode>:<remote>.<pipeline>` CLI targets and `<mode>:<item>` conditional configuration entries.
- **`sources`**: Named source directories packaged by `weft do`. Defaults to `.{ .src = ".\n!/weft" }`.
- **`environments`**: Reusable package and variable bundles referenced from `.env.uses` or `weft env`.
- **`pipelines`**: Task definitions keyed by pipeline name.
- **`remotes`**: Target hosts keyed by remote name.
- **Identifiers**: Workspace, pipeline, source, artifact, mode, environment, remote, cache, secret, port, and plugin names use `_` as their word separator. `-` is reserved as the delimiter composing task IDs (`<workspace>-<pipeline>-<deployment>`).

---

### `.sources`

Each entry maps a `<name>` to a source specification string: either a single-line relative directory path, or a multiline string where the first line is the root directory and subsequent lines are glob rules relative to that directory (blank lines and `#` comments are ignored):
It is important to note that ignore files above the .source base directory are not read. So a global `.gitignore` will not apply
if the source points to a subfolder.

```zig
.sources = .{
    // Include everything in backend/ not ignored by .gitignore/.weftignore/.ignore
    .backend = "backend/",

    // Exclude specific paths on top of ignore files
    .web =
    \\web/
    \\!node_modules/
    \\!*.log
    ,

    // Whitelist mode: when any positive pattern is present, only matched paths are included
    .migrations =
    \\.
    \\/migrations/
    \\/schema.sql
    \\!migrations/scratch/
    ,
},
```

- Positive patterns (`src/`, `/build.zig`, `*.zig`) include matching paths; `!`-prefixed patterns (`!dist/`, `!*.log`) exclude them. Rules are evaluated in order (last match wins), and directory patterns match nested files.
- When at least one positive include pattern is present, only matched paths are included; when only exclude patterns (or no patterns) are present, everything not ignored by `.gitignore`, `.weftignore`, or `.ignore` is included by default.
- Patterns without a `/` match at any depth; prefix with `/` or `./` to anchor to the source root.
- `.git`, `.jj`, `weft/do`, and `weft/cache` are always excluded.



---

### `.pipelines`

Each entry under `.pipelines` is declared as `.<pipeline_name> = .{ ... }`; the map key is the pipeline's identifier (do not write a `.name` field inside the entry). Pipeline names must start with an ASCII letter and contain only ASCII alphanumeric characters or `_`; hyphens are not allowed.

#### Pipeline Schema

```zig
struct {
    in: []const []const u8 = &.{},
    out: ?[]const []const u8 = null,
    run: ?Run = null,
    on: ?[]const []const u8 = null,
    keep: Map([]const u8) = .{},
    env: struct {
        uses: []const []const u8 = &.{},
        pkgs: []const []const u8 = &.{},
        paths: []const []const u8 = &.{},
        mounts: []const Scope.Mount = &.{},
        vars: Map(?[]const u8) = .{},
        namespace: struct {
            calls: []const []const u8 = &.{},
            uses: []const []const u8 = &.{},
            vars: Map([]const u8) = .{},
            vars_from: []const []const u8 = &.{},
            pkgs: []const []const u8 = &.{},
            paths: []const []const u8 = &.{},
            mounts: []const []const u8 = &.{},
        } = .{},
    } = .{},
    sibling: HandleSibling = .{ .then = .ignore },
    service: ?Service = null,
    tune: Tune = .{},
    timeout: ?u32 = null,
    retries: u16 = 10,
    restart: bool = false,
}
```

#### `.in`, `.out`, and Mode Filtering

- **Source inputs (`@<source>`)**: References an entry in `.sources` (e.g. `"@web"`, or `"@src"` for the default root source). Extracted directly into the task's working directory.
- **Artifact inputs (`<artifact>`)**: References an output produced by another pipeline. Mounted read-only at `$IN/<artifact>/`.
- **Outputs (`.out`)**: When `null` (default), the pipeline implicitly declares a single output named `<pipeline_name>` at `$OUT/<pipeline_name>/`. Set `.out = .{}` for tasks that produce no artifacts, or `.out = .{ "bin", "assets" }` for multiple named outputs.
- **Mode filtering**: Entries in `.in`, `.out`, `.keep`, `.env.uses`, `.env.pkgs`, `.env.paths`, `.env.mounts`, `.env.vars` keys, `.env.namespace.calls` bind names, `.env.namespace.uses`, `.env.namespace.vars` keys, `.env.namespace.vars_from`, `.env.namespace.pkgs`, `.env.namespace.paths`, and `.env.namespace.mounts` may be prefixed with `<mode>:` (e.g. `"prod:migrate"`, `.@"prod:LOG_LEVEL" = "info"`, or `"prod:http"`), activating that entry only when running in `<mode>`. A trailing-colon shorthand `"<mode>:"` (e.g. `"prod:"`) expands to `"<mode>:<mode>"`, useful in `.env.uses` when an environment shares the mode's name.

#### `.run`

```zig
union(enum) {
    script: []const u8,
    file: []const u8,
    nothing,
}
```

- `null` (default): Loads `weft/<pipeline_name>` or `weft/<pipeline_name>.*`.
- `.{ .file = "build_common" }`: Loads `weft/build_common` or `weft/build_common.*`.
- `.{ .script = "#!/bin/sh\necho hello\n" }`: Inline entry script (must start with `#!`; capped at 16 KiB).
- `.nothing`: Virtual target that spawns no remote process, used to group upstream dependencies in `.in` (e.g. `.all = .{ .in = .{ "web_build", "api_build" }, .run = .nothing }`).

#### `.on`

Optional list of remote group tags (`?[]const []const u8`). When `null`, the pipeline may run on any remote. When set (e.g. `.on = .{ "build", "x86" }`), the pipeline is restricted to remotes whose `.groups` string contains at least one matching tag.

#### `.keep`

Maps persistent cache names to relative paths inside the task's working directory:

```zig
.keep = .{
    .cargo_target = "target/",
    .web_modules = "node_modules/",
    .@"prod:build_cache" = ".cache/",
},
```

Each entry mounts (or symlinks when `isolate.mount = false`) `/var/lib/weft/workspace/<workspace>/keep/<cache_name>/` at `<relative_workdir_path>`. Cache names may be prefixed with `<mode>:`.

#### `.sibling`

```zig
struct {
    then: union(enum) { kill, ignore, fail, skip },
    wait: u32 = 0,   // seconds to wait for active siblings to exit
    poll: u32 = 5,   // polling interval in seconds while waiting
}
```

Controls how the supervisor handles already-active tasks for the same `<workspace>/<pipeline>` (discovered via `/var/lib/weft/active/`):

- If `wait > 0`, polls every `poll` seconds for up to `wait` seconds for active siblings to exit.
- If siblings remain active after `wait` expires:
  - `.kill`: Sends `SIGTERM` to each sibling's supervisor and waits for termination before spawning.
  - `.ignore` *(default)*: Runs concurrently alongside existing siblings.
  - `.fail`: Fails the new task immediately.
  - `.skip`: Marks the new task `.skipped` and exits without running the script, but without marking it as failed either.

#### `.service`

```zig
struct {
    ready: union(enum) {
        after: u32,   // auto-ready after N seconds alive (or earlier via `weft supervised ready`)
        within: u32,  // must call `weft supervised ready` within N seconds, else failed
    },
    siblings: enum {
        start,        // handle .sibling before spawning (default)
        ready,        // defer .sibling handling until this service transitions to .serving
    } = .start,
}
```

Marks a pipeline as a long-running service. Once ready, its status transitions from `.running` to `.serving`, outputs are harvested, and `weft do` treats the step as complete unless `--follow` is passed. `.service.ready` is independent of `.timeout`, which limits total lifetime across both `.running` and `.serving`.

#### `.env`, `.environments`, and `.env` Files

Top-level `.environments` entries share the same fields as a pipeline's `.env`:

```zig
// Schema for each entry in .environments and for pipeline.env
struct {
    uses: []const []const u8 = &.{},        // parent .environments names (up to 100 levels deep)
    pkgs: []const []const u8 = &.{},        // Nix store identifiers "<hash>-<name>-<version>"
    paths: []const []const u8 = &.{},       // extra PATH entries prepended alongside pkgs
    mounts: []const struct {
        []const u8,                         // target path inside sandbox
        enum { tmpfs, read, read_write, shared },
        []const u8,                         // host source path (or size/options for tmpfs)
    } = &.{},
    vars: Map(?[]const u8) = .{},           // literal value, or null to resolve from .env files
    namespace: struct {
        calls: []const []const u8 = &.{},   // top-level .calls bind names to invoke
        uses: []const []const u8 = &.{},    // shorthand: import vars, pkgs, paths, and mounts from listed namespaces
        vars: Map([]const u8) = .{},        // explicit var mappings: .VAR = "<bind>.<key>"
        vars_from: []const []const u8 = &.{}, // bulk-import all vars from listed plugin call binds
        pkgs: []const []const u8 = &.{},    // merge pkgs from listed plugin call binds
        paths: []const []const u8 = &.{},   // merge paths from listed plugin call binds
        mounts: []const []const u8 = &.{},  // merge mounts from listed plugin call binds
    } = .{},
}
```

- **`.uses` vs `.namespace.vars_from`**: `.uses` merges `pkgs`, `paths`, `mounts`, `calls`, and `*_links` from parent `.environments` and exposes each parent environment as a namespace in resolution (without copying `parent.vars` automatically). `.namespace.vars_from` works on both `.environments` and `.pipelines` and accepts **parent environment names** (from `.uses`, importing all their vars at client-side resolution) as well as **plugin call binds** (from `.namespace.calls`), with explicit `.vars` and `.namespace.vars` taking precedence. `.namespace.vars` likewise supports `"<parent_env>.<VAR>"` in addition to `"<call_bind>.<key>"` and `".<key>"`.
- **`.mounts` modes**: `tmpfs` mounts an in-memory tmpfs; `read` and `read_write` bind-mount a host path read-only or read-write; `shared` creates a kernel `MOUNT_ATTR_IDMAP` bind mount mapping on-disk `0:0` (`root:root`) to the task's workspace UID/GID so multiple workspaces can safely share a directory without exposing it as world-writable. Client-specified absolute host paths in `.env.mounts` require the `host_mount` daemon permission, whereas mounts returned by plugins do not.

When a `.vars` entry has value `null`, Weft resolves `<KEY>` from project `.env` files in order:
1. `.env.<pipeline_or_env_name>` in the project root
2. `.env` in the project root
3. Inherited parent environments listed in `uses`

If a `null` variable cannot be resolved in any of these, `weft check` and `weft do` fail with an error.

#### `.tune`

```zig
struct {
    cpu: struct {
        max: ?u64 = null,              // cgroup v2 cpu.max quota (microseconds)
        quota: ?u64 = null,            // cgroup v2 cpu.max period (microseconds)
    } = .{},
    mem: struct {
        max: ?u64 = null,              // cgroup v2 memory.max (bytes)
        high: ?u64 = null,             // cgroup v2 memory.high (bytes)
        oom_score_adjust: ?i32 = null, // /proc/self/oom_score_adj (-1000..1000)
        swap: struct {
            max: ?u64 = null,          // cgroup v2 memory.swap.max (bytes)
        } = .{},
    } = .{},
    net: struct {
        private: bool = false,         // unshare CLONE_NEWNET (loopback only)
        hosts: []const u8 =
            \\127.0.0.1 localhost localhost.localdomain
            \\::1 localhost localhost.localdomain
            \\
        ,
    } = .{},
    io: struct {
        io_weight: ?u32 = null,        // cgroup v2 io.weight (1..10000)
        pids_max: ?u64 = null,         // cgroup v2 pids.max
        isolate_host_bin: bool = false,// omit host /bin and /lib* mounts (Nix-only)
    } = .{},
}
```

**Example `.tune`:**

```zig
.tune = .{
    .cpu = .{ .max = 200_000, .quota = 100_000 }, // 2 CPUs
    .mem = .{ .max = 2 * 1024 * 1024 * 1024 },    // 2 GiB
    .net = .{ .private = true },                  // no external network during build
    .io = .{
        .pids_max = 256,
        .isolate_host_bin = true,
    },
},
```

#### `.timeout`, `.retries`, `.restart`

- `timeout` (`?u32`, default `null`): Global lifetime limit in seconds across both `.running` and `.serving`. On expiration, the supervisor terminates the task and marks it `.failed`.
- `retries` (`u16`, default `10`): Automatic retry attempts on failure during `weft do` / `weft resume`.
- `restart` (`bool`, default `false`): When `true`, the daemon automatically respawns the task on startup if its symlink in `/var/lib/weft/active/` existed prior to a reboot or daemon restart (requires `task_restart` workspace permission).

---

### `.remotes` and Client Configuration (`client.zon`)

In `weft/weft.zon`, each entry under `.remotes` follows:

```zig
struct {
    address: ?[]const u8 = null, // null = look up address in ~/.config/weft/client.zon
    groups: []const u8 = "",     // space-separated group tags matched by pipeline .on
}
```

Supported `.address` formats:
- `"{domain|ip}[:port]"` — direct TCP connection (defaults to port `9338`).
- `"!<script> [args...]"` — spawns `<script>` and runs the encrypted wire protocol over its `stdin`/`stdout` (useful for SSH stdio proxies, tunnels, or custom transports).
- `"~<script> [args...]"` — spawns `<script>`, reads a resolved address (`host:port` or `!<script>`) from the first line of its `stdout`, and keeps the provider process alive for the session (useful for ephemeral tunnels or cloud instances).
- `null` — looks up the remote's address by name in the user's `~/.config/weft/client.zon`.

User-level configuration lives in `$XDG_CONFIG_HOME/weft/client.zon` (or `~/.config/weft/client.zon`, falling back to `config.zon`):

```zig
// Schema for ~/.config/weft/client.zon
struct {
    remotes: Map([]const u8) = .{ .local = "127.0.0.1:9338" },
    compress: bool = true,
    decompress: bool = true,
}
```

**Example `~/.config/weft/client.zon`:**

```zig
.{
    .remotes = .{
        .local = "127.0.0.1:9338",
        .prod = "195.201.10.42:9338",
        .bastion = "!ssh-proxy prod-bastion",
        .ephemeral = "~start-tunnel prod",
    },
    .compress = true,
    .decompress = true,
}
```

- `compress` / `decompress`: Controls whether the client compresses outbound archive streams and requests compressed inbound streams (`zstd`).
- Connection scripts referenced by `!<script>` or `~<script>` are searched in `~/.config/weft/`, `weft/`, and the project root.

---

## 7. Daemon and Supervisor Internals

### Daemon Configuration (`/etc/weft/weft.zon`)

```zig
struct {
    port: u16 = 9338,
    isolate: Isolate = .kvm,
    scale: Scale = .small,
    retention: struct {
        artifacts: u32 = 2,
        archive: u32 = 10,
        keep_nar: bool = false,
    } = .{},
    log_level: domain.log.Level = .info,
    uid_start: u32 = 60000,
}
```

- `retention`: Number of recent deployments for which the daemon retains harvested output directories (`artifacts`, default `2`) and task status/log records (`archive`, default `10`) per workspace, enforced automatically whenever a new task is spawned. When `keep_nar` is `false` (default), downloaded `.nar` archives in `/var/lib/weft/nix/nar/` are deleted after unpacking into `/var/lib/weft/nix/store/`; set `keep_nar = true` to retain them for offline reinstalls.
- `uid_start`: Starting UID for newly allocated workspace users (default `60000`). Only used to seed `/var/lib/weft/workspace/uid` when that counter file is missing or empty; changing it on an existing host requires updating the counter and existing workspace UIDs manually.

#### Isolation Profiles (`Isolate`)

| Profile | `cgroups` | `mount` | `pid` | `net` | `bin` | Target Environment |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| `kvm` *(default)* | `true` | `true` | `true` | `true` | `true` | Bare-metal hosts and KVM/QEMU virtual machines |
| `lxc` | `false` | `true` | `true` | `true` | `true` | LXC containers without cgroup v2 delegation |
| `vz` | `false` | `false` | `false` | `false` | `true` | OpenVZ / Virtuozzo / Colab containers blocking `unshare` and `mount` |

When `isolate.bin` (daemon-wide) or a pipeline's `tune.io.isolate_host_bin` is `true`, the supervisor does not bind-mount `/var/lib/weft/bin`, host library directories (`/lib`, `/lib64`, `/usr/lib`, `/usr/lib64`), or `/etc/ld.so.cache` into the task sandbox. Set `.isolate = .{ .bin = false, ... }` in `/etc/weft/weft.zon` to expose host coreutils and shared libraries to mount-isolated tasks by default.

#### Scale Profiles (`Scale`)

| Profile | Target Host | `max_workers` | `max_clients` | `queue_size` | `max_nix_downloads` | `compress` | `decompress` |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `atomic` | 128 MiB RAM, 1 vCPU (micro VPS / Pi) | `2` | `2` | `2` | `1` | `false` | `false` |
| `tiny` | 256–512 MiB RAM, 1 vCPU (budget VPS) | `4` | `4` | `4` | `2` | `false` | `true` |
| `small` *(default)* | 1–4 GiB RAM, 2–4 vCPU (standard VPS) | `8` | `8` | `4` | `4` | `false` | `true` |
| `large` | 8+ GiB RAM, 4+ vCPU (build / dedicated) | `32` | `32` | `8` | `6` | `true` | `true` |

- `max_clients`: Maximum simultaneous persistent client sessions (`Warp`s). Each connected client holds one encrypted `Warp` session (~40–60 KiB RAM idle).
- `max_workers`: Maximum simultaneous active RPC handlers across all clients, and also the per-client `Warp` zocket limit (negotiated automatically during handshake). Small RPCs (`task_poll`, `task_spawn`, `artifact_has`) use ~25–45 KiB while active; live `weft remote monitor` streams use ~85 KiB; bulk transfers (`artifact`/`cache` push/pull) peak at ~128–256 KiB of compression/transfer buffers plus up to `queue_size × 64 KiB` of in-flight packets.
- `queue_size`: Credit-based flow-control window (in packets, max 64 KiB each) per active `Zocket`. Higher values improve bulk transfer pipelining on high-latency links at the cost of higher peak in-flight RAM (`queue_size × 64 KiB` per active bulk transfer).
- `max_nix_downloads`: Maximum concurrent Nix package downloads and NAR unpacks per task supervisor. Each concurrent cold `xz`/`zstd` NAR unpack transiently allocates 8–24 MiB, so lower values (`1`–`2`) prevent OOMs on 128–512 MiB hosts.
- `compress` / `decompress`: Enables `zstd` compression/decompression for outbound/inbound artifact and cache transfers (saves bandwidth; adds ~64–128 KiB per active transfer).

---

### Client Authorization (`/etc/weft/clients/`)

Authorized clients are stored as directories under `/etc/weft/clients/<name>/`:

```text
/etc/weft/clients/<name>/
├── key                    # 64-character hex Ed25519 public key
├── daemon/                # Optional daemon-wide permission marker files
│   ├── monitor
│   ├── workspace
│   └── workspace_system
└── <workspace_pattern>/   # Optional workspace permission marker files
    ├── task_spawn
    ├── task_logs
    └── ...
```

- **Daemon permissions** (`daemon/`):
  - `monitor` — stream host/system metrics (`weft remote monitor`); checked live on every stats tick so revoking disconnects open streams
  - `workspace` — full access to all non-`@` workspaces
  - `workspace_system` — full access to all `@`-prefixed system workspaces (e.g. `@weft`, used by `weft env` for Nix provisioning)
  - `host_mount` — allow mounting arbitrary absolute host paths via `env.mounts` (plugin-supplied mounts do not require this permission)
  - Templates: `none`, `all`, `monitor`, `sudo` (enables all daemon permissions)
- **Workspace permissions** (`<pattern>/`):
  - `task_spawn`, `task_kill` (also required to spawn tasks with `.sibling.then = .kill`), `task_logs`, `task_monitor`, `task_restart` (required to spawn tasks with `.restart = true`)
  - `artifact_push`, `artifact_pull`
  - `cache_push`, `cache_pull`
  - `create` — allow creating a new workspace directory on first write
  - Templates: `none`, `all`, `read` (`task_logs+task_monitor+artifact_pull+cache_pull`), `deploy` (`read+task_spawn+task_restart+artifact_push+cache_push`), `monitor` (`task_monitor`), `sudo` (enables all workspace permissions)
- **Modifiers**: Permission specs in `add` and `update` support `+` and `-` modifiers (e.g. `read+task_spawn`, `sudo-task_kill`, `+monitor`, `-cache_push`).
- **Workspace pattern syntax**: Dot-separated segments `seg[.seg ...][.]` of ASCII alphanumeric characters or `_` where `_` matches any single segment and a trailing `.` matches any prefix:
  - `myapp` — matches only `myapp`
  - `_` — matches any single-segment workspace (`foo`, `bar`)
  - `_.` — matches any non-system workspace (`foo`, `foo.bar`, ...)
  - `acme.` — matches `acme`, `acme.api`, `acme.api.v2`, ...
  - `_.prod` — matches `api.prod`, `web.prod`
  - `@system._` — matches `@system.foo`
  - All matching patterns for a workspace are unioned together.
- **Reserved `@` workspaces**: Patterns without a leading `@` (such as `_` or `_.`) never match `@`-prefixed system workspaces; a client only matches an `@` workspace if it has the `workspace_system` daemon permission or a rule pattern starting with `@`.
- **Manual filesystem management**: Because each permission is an empty marker file, you can manage clients directly with standard shell tools (`rm -r`, `rm`, `touch`) using `weft daemon client path`, then apply changes with `sudo weft daemon reload`.
- **Synthetic plugin identities (`@plugin.<name>`)**: When the daemon loads a plugin, `ClientManager` automatically registers an in-memory client identity for `@plugin.<name>` (no `key` file needed) with `.all` permissions on the `@plugin.<name>` workspace. Optional additional rules can be placed under `/etc/weft/clients/@plugin.<name>/`.

---

### Daemon Filesystem Layout (`src/domain/paths.zig`)

- `/etc/weft/weft.zon` — Daemon configuration (`0600`).
- `/etc/weft/clients/<name>/` — Authorized clients (`key`, `daemon/<perm>`, `<workspace_pattern>/<perm>`).
- `/var/lib/weft/bin/` — Hardlinks (with copy fallback) to host coreutils (`sh`, `bash`, `cp`, `mv`, `rm`, `tar`, `gzip`, `zstd`, `grep`, `sed`, `awk`, `find`, `weft`, etc.) bind-mounted as `/bin` inside mount-isolated sandboxes when host binary isolation is disabled. The active `weft` binary is always bind-mounted read-only at `/usr/local/bin/weft` even when `isolate.bin` is `true`.
- `/var/lib/weft/nix/store/` — Shared unpacked Nix store closures guarded by `/var/lib/weft/nix/store/.lock`, with cached NAR info in `/var/lib/weft/nix/narinfo/`.
- `/var/lib/weft/worlds/` — Versioned `weft.<uuid>` binary snapshots ("world ages") guarded by `/var/lib/weft/worlds/.lock`. On `weft daemon run`, the daemon garbage-collects unreferenced world binaries, snapshots its own executable (hardlink with copy fallback), and `execve`s into that snapshot so upgrading `weft` on disk never breaks running tasks or in-flight supervisor launches.
- `/var/lib/weft/active/` — Symlinks named `<workspace>-<pipeline>-<deployment>` pointing to `/var/lib/weft/workspace/<workspace>/task/<pipeline>/<deployment>/` for active tasks. On startup, the daemon scans this directory to prune stale links and respawn tasks configured with `restart = true` under their recorded world binary.
- `/var/lib/weft/workspace/<workspace>/`:
  - `uid` — Monotonically allocated unprivileged UID for the workspace user (`weft-<workspace>`).
  - `home/` — Persistent home directory for the workspace user.
  - `keep/<cache>/` — Persistent workspace caches.
  - `artifact/<artifact>/<deployment>/` — Immutable harvested output artifacts and uploaded sources.
  - `task/<pipeline>/<deployment>/` — Task `spec`, combined stdout/stderr `log`, `world` (UUIDv7 of the world binary running the task), and `status`.
  - `scratch/<pipeline>/<deployment>/` — Execution working directory (`cwd/`) and staged outputs (`out/<output>/`).
- `/run/weft/` — Daemon `pid`, `weft.pipe` UNIX socket, and per-task runtime directories `/run/weft/<workspace>/<pipeline>/<deployment>/` (`pid` of the supervisor, `supervisor.sock` task-to-supervisor UNIX socket, `in` stdin FIFO, and `root/` sandbox mount point).

---

### Supervisor Lifecycle (`src/supervisor/`)

When a task is spawned, the daemon starts a detached `weft supervisor supervise` process, which orchestrates a three-stage `supervise` → `init` → `spawn` hierarchy:

1. **Preparation (`src/supervisor/supervise.zig`)**: Allocates or reads the workspace UID, creates the `/var/lib/weft/active/` symlink, transitions status to `preparing`, records the active world UUID in `world`, downloads and unpacks any missing Nix packages from `cache.nixos.org`, and creates and `chown`s `home/`, `cwd/`, `out/<output>/`, and `keep/<cache>/`.
2. **Sibling resolution**: Scans `/var/lib/weft/active/` for other active tasks of the same `<workspace>/<pipeline>` (skipping itself) and enforces `sibling.wait` and `sibling.then`. When `.service.siblings = .ready`, this step is deferred until the new service transitions to `.serving`.
3. **Isolation and monitoring**:
   - If `isolate.pid` is enabled, unshares `CLONE_NEWPID` so the child `weft supervisor init` process runs as PID 1 inside the namespace; otherwise `init` calls `setsid()`.
   - If `isolate.cgroups` is enabled, creates `/sys/fs/cgroup/weft/<workspace>-<pipeline>-<deployment>` and applies `tune` limits (`init` itself remains outside the task cgroup).
   - Opens the per-task `supervisor.sock` UNIX socket (`chown`ed to the workspace UID, mode `0600`), monitors `init` via `pidfd_open`, and polls `pid_fd`, `signalfd` (`SIGTERM`, `SIGTSTP`, `SIGCONT`), and `supervisor.sock` together—enforcing `spec.timeout`, handling `weft supervised ready` (over ZOTO) and `.service.after` deadlines to transition `.running` → `.serving`.
4. **Sandbox setup and reaping (`weft supervisor init`, `src/supervisor/init.zig`)**:
   - Stays as root outside the task cgroup. When `isolate.cgroups` is enabled, opens `<cgroup>/cgroup.procs` before `pivot_root` so it can be passed as an inherited file descriptor to `spawn`.
   - When `isolate.mount` is `true`, unshares `CLONE_NEWNS | CLONE_NEWUTS | CLONE_NEWIPC` (plus `CLONE_NEWNET` when `net.private` is set), mounts a `16m` `tmpfs` at `root/`, writes minimal `/etc/passwd`, `/etc/group`, and `/etc/hosts`, bind-mounts `/nix/store`, `/proc`, `/tmp`, `/dev/shm`, device nodes, DNS/CA certificates (unless `net.private`), `/usr/local/bin/weft`, `/run/weft/supervisor.sock`, `/in/<artifact>`, `/out/<output>`, and `/work/<keep>` (plus `/bin`, `/usr/lib`, `/lib`, `/lib64`, and `/etc/ld.so.cache` unless `isolate.bin` or `tune.io.isolate_host_bin` is `true`), remounts `/` read-only, and calls `pivot_root`.
   - When `isolate.mount` is `false`, symlinks `/nix/store`, exposes inputs, outputs, and `keep` caches via symlinks inside `root/` and `cwd/`, and changes directory to `cwd/`.
   - Populates the environment, spawns `weft supervisor spawn`, closes its own `cgroup.procs` fd, and reaps descendant processes until `spawn` exits.
5. **Cgroup attachment, privilege drop, and exec (`weft supervisor spawn`, `src/supervisor/spawn.zig`)**:
   - When given `--cgroup-fd`, writes `"0\n"` to the inherited `cgroup.procs` fd to move itself into the task cgroup before any user code runs, closes the fd, and calls `unshare(CLONE_NEWCGROUP)`.
   - Clears supplementary groups, drops UID/GID via `setresgid`/`setresuid` to the workspace UID, sets `PR_SET_NO_NEW_PRIVS`, and calls `execve` on the entry script.
6. **Harvesting**: If `init` exits with code `0`, the supervisor transitions status to `harvesting`, recursively strips write permissions and resets ownership to `root:root` on each staged output directory, atomically moves each output to `artifact/<output>/<deployment>/`, and marks the task `done`. Otherwise, it marks the task `failed` (or `killed`) and tears down the cgroup and runtime directory.

---

## 8. Plugins

Weft plugins are daemon-side extensions that dynamically contribute environment variables and Nix packages to tasks before they spawn, and observe task lifecycle events.

### Architecture & Wire Protocol

- **Process isolation & bidirectional IPC**: The daemon discovers plugins under `/var/lib/weft/plugin/<name>/run` (supporting dot-namespaced names such as `builtin.port`) and launches each as a child process with argv `[run, <name>, <world_uuid>]`, communicating over `stdin`/`stdout` via a multiplexed `Warp` session (`src/daemon/PluginManager.zig`, `src/plugin.zig`). Plugins can call back into the daemon over that same `Warp` session using `plugin.Context` helpers (`connect`, `defaultWorkspace`, `taskSpawn`, `taskPoll`, `taskKill`), authenticated as `@plugin.<name>` with empty workspaces defaulting to `@plugin.<name>`.
- **Built-in & external plugins**: Built-in plugins live in `src/plugins/` and are installed with `sudo weft plugin <name> install` (which writes `/var/lib/weft/plugin/builtin.<name>/run` invoking the daemon's active world binary `/var/lib/weft/worlds/weft.<world_uuid> plugin <name> run`). Third-party plugins can be written as standalone executables placed at `/var/lib/weft/plugin/<name>/run` using the `weft.plugin.Plugin(T)` helper. To remove a plugin, delete its directory under `/var/lib/weft/plugin/` and restart the daemon.
- **Typed `Scope.Namespace` boundary**: Each plugin call receives `(task: Task.Id, spec: []const u8, namespace: Scope.Namespace)` and returns a `Scope.Namespace` containing `vars` (`Map([]const u8)`), `pkgs` (`[]const []const u8`), `paths` (`[]const []const u8`), `mounts` (`[]const Scope.Mount`), and `artifacts`.

### Built-in `builtin.port` Plugin

The built-in `port` plugin provides workspace-scoped ephemeral port allocation, service port discovery, and zero-downtime TCP proxying.

Install it on each daemon host that will use it (then restart the daemon so `PluginManager` loads it):

```bash
sudo weft plugin port install
```

All calls use a single unified format `builtin.port[:[[<ws>].][@]<name>]` (returning `port` in the call's namespace) with optional `.vars`:

| Call spec | Optional `.vars` | Behavior |
|---|---|---|
| `builtin.port` | `.host` | Ephemeral anonymous port tied to the calling task's lifetime (reaped when the task exits). |
| `builtin.port:<name>` | `.host` | Persistent private port in the calling workspace (returns the saved port if already bound, or allocates and persists a new one). |
| `builtin.port:.<name>` | `.host` | Persistent **exposed** port in the calling workspace (leading `.`), readable by other workspaces. |
| `builtin.port:<ws>.<name>` | — | Read-only cross-workspace lookup of an **exposed** port owned by `<ws>` (e.g. `builtin.port:ds.pg`). Fails if not found or not exposed. |
| `builtin.port:@<port\|name>` / `builtin.port:.@<name>` | `.host`, `.target_host` | `@` prefix enables zero-downtime TCP proxying on fixed `<port>` or persistent `<name>` / `.<name>`, forwarding `<host>:<listen_port>` → `<target_host>:<ephemeral_port>` and swapping atomically once the new deployment reaches `.serving`. |

#### Configuration (`/etc/weft/plugin/builtin.port/config.zon`)

Optional ZOTON configuration file reloaded live on `sudo weft daemon reload` (`ports` and `queue_size` apply on plugin start):

```zig
.{
    .ports = 4,                // Warp zocket count
    .queue_size = 2,           // Warp per-zocket queue size
    .port_min = 0,             // Optional lower bound (0 = OS ephemeral ports)
    .port_max = 0,             // Optional upper bound
    .default_host = "127.0.0.1",
    .allow_public_bind = false, // Allow binding non-loopback addresses
    .grace_period_s = 30,       // Grace window before reaping tasks without status yet
}
```

#### Zero-Downtime Rolling Deploys with `@` Proxying

When a pipeline calls `builtin.port:@<port|name>` (or `builtin.port:.@<name>`), the plugin keeps `<host>:<listen_port>` open across deployments:
1. On first deploy, the proxy starts listening on `<host>:<listen_port>` and forwards to the task's allocated backend port (`$PORT`).
2. On subsequent deploys of the **same `(workspace, pipeline)`**, the new task receives a fresh backend port while the proxy continues sending traffic to the old instance.
3. Once the new task transitions to `.serving` (via `.service.ready`), the proxy atomically switches new connections to the new backend port, and the supervisor kills the old sibling (when `.service.siblings = .ready` and `.sibling = .{ .then = .kill }`).
4. If the new task fails or is killed before becoming `.serving`, the swap is canceled and the old instance keeps serving uninterrupted.

State (persistent named ports, allocations, bindings, and active proxies) is stored as an atomic binary `zoto` file at `/var/lib/weft/plugin/builtin.port/state/state.zoto` guarded by `/var/lib/weft/plugin/builtin.port/state/.lock` (inspectable with `weft zoto decode` / `weft zoto edit` or `weft plugin port state`). Inspect it anytime with:

```bash
sudo weft plugin port state
```

**Example** (see also `examples/port-test/`):

```zig
.calls = .{
    .tmp_port = .{ .call = "builtin.port" },
    .pg_port = .{ .call = "builtin.port:ds.pg" }, // read exposed 'pg' port from workspace 'ds'
    .proxy_web = .{
        .call = "builtin.port:@8088",
        .vars = .{ .host = "0.0.0.0" },
    },
},
.pipelines = .{
    .serve_proxy = .{
        .in = .{"@public"},
        .out = .{},
        .run = .{ .file = "serve_proxy" },
        .sibling = .{ .then = .kill },
        .service = .{
            .ready = .{ .after = 5 }, // or .{ .within = 30 } + `weft supervised ready`
            .siblings = .ready,
        },
        .env = .{
            .namespace = .{
                .calls = .{"proxy_web"},
                .vars = .{ .PORT = "proxy_web.port" },
            },
        },
    },
    .lookup_bound = .{
        .out = .{},
        .run = .{ .file = "lookup_bound" },
        .env = .{
            .namespace = .{
                .calls = .{"pg_port"},
                .vars = .{ .PG_PORT = "pg_port.port" },
            },
        },
    },
},
```

### Built-in `builtin.secrets` Plugin

The built-in `secrets` plugin stores per-workspace secrets on the daemon host (as atomic `0600` files under `/var/lib/weft/plugin/builtin.secrets/state/<workspace>/<name>`, up to 32 KiB each) and injects them into task environments at spawn time.

Install it on each daemon host that will use it (then restart the daemon so `PluginManager` loads it):

```bash
sudo weft plugin secrets install
```

Manage secrets on the daemon host via CLI:

```bash
# Set a secret directly or from stdin (omit value to read raw stdin)
sudo weft plugin secrets set my_app db_password "s3cr3t"
printf '%s' "s3cr3t" | sudo weft plugin secrets set my_app db_password

# Read a secret
sudo weft plugin secrets get my_app db_password

# List all secrets across workspaces, or within a single workspace
sudo weft plugin secrets list
sudo weft plugin secrets list my_app
```

#### Call Format & Configuration (`/etc/weft/plugin/builtin.secrets/config.zon`)

Tasks request one or more secrets from their own workspace via `builtin.secrets:get:<name>[,<name>...]`, which returns each secret under its own key in the call's namespace:

```zig
.calls = .{
    .app_secrets = .{ .call = "builtin.secrets:get:db_password,jwt_secret" },
},
.pipelines = .{
    .backend = .{
        .env = .{
            .namespace = .{
                .calls = .{"app_secrets"},
                .vars = .{
                    .DB_PASSWORD = "app_secrets.db_password",
                    .JWT_SECRET = "app_secrets.jwt_secret",
                },
            },
        },
    },
},
```

Optional ZOTON config at `/etc/weft/plugin/builtin.secrets/config.zon` (`ports = 16`, `queue_size = 4`), reloaded on `sudo weft daemon reload`.

### Built-in `builtin.cache` Plugin

The built-in `cache` plugin (`src/plugins/Cache.zig`) provides shared ID-mapped (`MOUNT_ATTR_IDMAP`) and per-workspace compilation and package download caches.

Install it on each daemon host that will use it (then restart the daemon so `PluginManager` loads it):

```bash
sudo weft plugin cache install
```

#### Call Format & Pools

Calls use the syntax `builtin.cache:<item>[,<item>...][@<pool>]`, allowing multiple presets to be composed in a single call:

- **Default pool (`@shared`)** or **named shared pool (`@<pool>`)**: Stored on the host as `0700 root:root` under `/var/lib/weft/plugin/builtin.cache/state/<pool>/<bucket>` and mounted into tasks as `.shared` via `MOUNT_ATTR_IDMAP` (gated by `config.allow` workspace patterns).
- **Private pool (`@private`)**: Stored as `0700` owned by the workspace UID under `/var/lib/weft/plugin/builtin.cache/state/private/<workspace>/<bucket>` and mounted as `.read_write`.

#### Presets

| Item | Mount target | Exported `vars` | Extra `paths` |
|---|---|---|---|
| `cargo` | `cache/cargo` | `CARGO_HOME=/cache/cargo` | `/cache/cargo/bin` |
| `rustup` | `cache/rustup` | `RUSTUP_HOME=/cache/rustup` | — |
| `bun` | `cache/bun` | `BUN_INSTALL_CACHE_DIR=/cache/bun` | — |
| `npm` | `cache/npm` | `NPM_CONFIG_CACHE=/cache/npm` | — |
| `pub` | `cache/pub` | `PUB_CACHE=/cache/pub` | — |
| `gradle` | `cache/gradle` | `GRADLE_USER_HOME=/cache/gradle` | — |
| `zig` | `cache/zig` | `ZIG_GLOBAL_CACHE_DIR=/cache/zig` | — |
| `go` | `cache/go` | `GOMODCACHE=/cache/go/mod`, `GOCACHE=/cache/go/build` | — |
| `uv` | `cache/uv` | `UV_CACHE_DIR=/cache/uv` | — |
| `pip` | `cache/pip` | `PIP_CACHE_DIR=/cache/pip` | — |
| `dir:<name>` | `cache/<name>` | `CACHE_DIR=/cache/<name>` | — |

#### Configuration (`/etc/weft/plugin/builtin.cache/config.zon`)

Optional ZOTON configuration reloaded on `sudo weft daemon reload`:

```zig
.{
    .ports = 4,            // Warp zocket count
    .queue_size = 2,       // Warp per-zocket queue size
    .allow = &.{"*"},      // Workspace patterns permitted to access shared pools
}
```

#### CLI Management

```bash
# Show file count and disk usage per pool/bucket
sudo weft plugin cache stats

# Clear a specific pool or pool/bucket, or omit target to clear all caches
sudo weft plugin cache clear shared/cargo
sudo weft plugin cache clear
```

**Example (`weft/weft.zon`):**

```zig
.calls = .{
    .rust_cache = .{ .call = "builtin.cache:cargo,sccache" },
},
.pipelines = .{
    .backend_build = .{
        .in = .{"@backend"},
        .env = .{
            .namespace = .{
                .calls = .{"rust_cache"},
                .uses = .{"rust_cache"},
            },
        },
    },
},
```

### Configuring Plugin Calls in `weft/weft.zon`

Plugin calls are defined once in the top-level `.calls` map (guaranteeing globally unique namespace names with zero collisions) and referenced by name in `.env.namespace.calls` (both in reusable `.environments.<name>` and per-pipeline `.env`):

```zig
.calls = .{
    .http = .{
        .call = "builtin.port:api",       // "<plugin>:<spec>"
        .vars = .{ .host = "127.0.0.1" }, // literal vars -> in.vars
    },
    .check = .{
        .call = "scanner:verify",
        .artifacts = .{ .bin = "api_build" }, // validated against pipeline .in
        .namespace = .{
            .vars = .{ .port = ".PORT" },     // leading '.' reads PORT from the invoking env/task
        },
    },
},
.environments = .{
    .web_port = .{
        .namespace = .{
            .calls = .{"http"},
            .vars = .{ .PORT = "http.port" }, // pull `port` from `http` namespace
        },
    },
},
.pipelines = .{
    .api_serve = .{
        .in = .{ "@api", "api_build" },
        .env = .{
            .uses = .{"web_port"},
            .vars = .{
                .PORT = null, // inherits `http.port` from `web_port`
            },
            .namespace = .{
                .calls = .{"check"}, // mode prefixes work here too, e.g. "prod:check"
                .pkgs = .{"check"}, // include package set returned by `check`
            },
        },
    },
}
```

- **Call format (`<plugin>:<spec>`)**: Weft routes the call to `<plugin>` and passes the raw `<spec>` string after the first `:` directly to the plugin.
- **typed fields**:
  - Top-level `.calls` entries accept `.vars` (literal strings), `.artifacts` (validated against the pipeline's `.in`), and `.namespace.vars` (variable references).
  - Variable references always have the form `"<bind>.<key>"` (from an earlier call's returned namespace), `"<parent_env>.<VAR>"` (from a parent environment listed in `.uses`), or `".<key>"` (leading `.` for a variable in the enclosing environment/pipeline).
  - `.env.namespace` accepts `calls` (bind names to execute), `uses` (shorthand importing `vars`, `pkgs`, `paths`, and `mounts` from listed plugin call binds or `.uses` parent environments in one line), `vars` (explicit `<bind>.<key>` / `<parent_env>.<VAR>` mappings), `vars_from` (bulk-import all vars from listed plugin call binds or `.uses` parent environments, without overriding explicit `.vars` or `.namespace.vars`), `pkgs` (merge Nix package sets), `paths` (merge extra `PATH` entries), and `mounts` (merge sandbox mounts).
- **Execution order & static checking**: Calls execute sequentially in flattened `.env.uses` → pipeline order. `weft check` statically verifies `<plugin>:<spec>` syntax, variable cycles, out-of-order namespace references, duplicate call binds, and artifact references before anything is sent to a remote daemon.
- **Evaluation (`Task.Plan` → `Task.Spec`)**: The client flattens environments and collapses variable aliases into a `Task.Plan`. On spawn, the daemon evaluates `plan.calls` sequentially into a `Scope`, materializes a concrete `Task.Spec` once at the end, notifies plugins (`notify_task_spawn`), writes `spec` to disk, and spawns the supervisor.

---

## 9. GitHub Actions

Weft provides a composite GitHub Action (`ken-morel/weft`) for Linux `x86_64` and `aarch64` runners (outputs: `arch`, `public-key`).

### Local Runner Builds (with Nix & Keep Caching)

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ken-morel/weft@nightly
        with:
          version: nightly          # Release tag or 'nightly'
          daemon: kvm-small         # Installs the weft daemon and registers runner key as sudo
          cache-nix: false           # Don't cache /var/lib/weft/nix/store
          cache-keep: true          # Caches /var/lib/weft/workspace/<ws>/keep
          cache-home: true          # Caches /var/lib/weft/workspace/<ws>/home
      - run: weft do build
```

### Deploying to a Remote Daemon (Scoped CI Client)

1. Generate a dedicated CI client seed key (`weft key gen`), store it in your repository secrets as `WEFT_CLIENT_KEY`, and derive its public key with `weft key pub <seed_file>`.
2. Register the CI key on the target daemon with minimal workspace permissions:
   ```sh
   sudo weft daemon client add ci <64hex_pubkey> none myapp=deploy
   # OR
   ssh root@remote weft daemon client add ci <64hex_pubkey> none myapp=deploy
   ```
3. Configure the workflow step without `daemon` (client-only):
   ```yaml
   - uses: ken-morel/weft@nightly
     with:
       version: nightly
       client-key: ${{ secrets.WEFT_CLIENT_KEY }}
       client-config: |
         .{ .remotes = .{ .prod = "195.201.10.42:9338" } }
   - run: weft do prod.deploy
   ```
example:
```sh
# generate a new seed
weft key gen > /tmp/key.seed

# store the ed25519 seed in secrets
cat /tmp/key.seed | base64 -w0 | gh secret set WEFT_CLIENT_KEY

# register the runner
ssh root@myremote weft daemon client add gh-ci $(weft key pub /tmp/key.seed) none myapp=deploy

# cleanup
rm /tmp/key.seed
```

| Input | Description |
| :--- | :--- |
| `version` | Release tag, `latest`, or `nightly` (default: `nightly`) |
| `daemon` | Daemon install template (`kvm`, `kvm-small`, `lxc`, `vz`, `default`). Omit for client-only jobs |
| `client-key` | 64-char hex or base64 Ed25519 private key seed written to `~/.config/weft/key` |
| `client-config` | Contents written to `~/.config/weft/client.zon` |
| `daemon-config` | Contents written to `/etc/weft/weft.zon` |
| `authorized-keys` | Newline-separated entries (`<64hex> [daemon_perms] [pattern=perms ...]` or `<name> <64hex> [daemon_perms] [pattern=perms ...]`) registered via `weft daemon client add` |
| `cache-nix` | Cache `/var/lib/weft/nix/store` across runs (`true`/`false`) |
| `cache-keep` | `true` (auto-detect workspace from `weft/weft.zon`) or comma/newline-separated workspace names |
| `cache-home` | Cache `/var/lib/weft/workspace/<ws>/home` (`true` to auto-detect or comma/newline-separated workspace names) |
| `cache-key-prefix` | Prefix for GitHub Actions cache keys (default: `weft`) |

---

## License

MIT — see [LICENSE](LICENSE).
