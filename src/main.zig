const std = @import("std");
const builtin = @import("builtin");

const argz = @import("argz");
const build = @import("build");
pub const version_str: []const u8 = build.version_str;
const errs = @import("errs");
const sizes = @import("sizes");

const ClientInstall = @import("client/ClientInstall.zig");
const cmd_artifact = @import("client/cmd_artifact.zig");
const cmd_cache = @import("client/cmd_cache.zig");
const cmd_check = @import("client/cmd_check.zig");
const cmd_env = @import("client/cmd_env.zig");
const cmd_init = @import("client/cmd_init.zig");
const cmd_remote = @import("client/cmd_remote.zig");
const cmd_task = @import("client/cmd_task.zig");
const cmd_zoto = @import("client/cmd_zoto.zig");
const Deployment = @import("client/Deployment.zig");
const cmd_do = @import("client/do.zig");
const Project = @import("client/Project.zig");
const Remote = @import("client/Remote.zig");
const Step = @import("client/Step.zig");
const ClientManager = @import("daemon/ClientManager.zig");
const clinternal = @import("daemon/clinternal.zig");
const Daemon = @import("daemon/Daemon.zig");
const DaemonInstall = @import("daemon/DaemonInstall.zig");
const domain = @import("domain/domain.zig");
const version_desc = domain.version_desc;
pub const proto = @import("domain/proto.zig");
pub const Task = @import("domain/Task.zig");
pub const Term = @import("domain/Term.zig");
pub const Weft = @import("domain/Weft.zig");
const nix = @import("nix/nix.zig");
pub const plugin = @import("plugin.zig");
const plugins = @import("plugins.zig");
const supervisor = @import("supervisor/supervisor.zig");
pub const Identity = @import("wire/Identity.zig");

const log = std.log.scoped(.default);
const include_daemon = builtin.target.os.tag == .linux;

pub const version: std.SemanticVersion = .parse(version_str) catch unreachable;

pub const std_options: std.Options = .{
    .fmt_max_depth = 10,
    .log_level = .debug,
    .logFn = @import("domain/log.zig").logFn,
    .http_enable_ssl_key_log_file = false,
};

const Argz = union(enum) {
    pub const doc =
        \\Weft — Linux deployment and task orchestration tool
        \\https://github.com/ken-morel/weft
    ;
    pub const doc_daemon = "Install, run, reload, and manage the local daemon (requires root)";
    pub const doc_plugin = "Run, install, or manage built-in weft plugins";
    pub const doc_supervised = "Communicate with the task supervisor from inside a running task";
    pub const doc_init = "Initialize a new weft project in the current directory";
    pub const doc_check = "Validate weft/weft.zon, scripts, dependencies, and env vars";
    pub const doc_do = "Run one or more pipeline targets in a new deployment";
    pub const doc_env = "Run a shell or command using a pipeline or environment's Nix packages and vars";
    pub const doc_resume = "Resume an interrupted or failed deployment";
    pub const doc_artifact = "Transfer or inspect deployment artifacts";
    pub const doc_cache = "Transfer or inspect persistent workspace caches (.keep)";
    pub const doc_task = "Spawn, kill, stream logs, or monitor individual tasks";
    pub const doc_remote = "Provision, register keys on, or monitor remote hosts";

    daemon: union(enum) {
        pub const hidden = !include_daemon;
        pub const doc =
            \\Install, run, reload, and administer the local weft daemon (requires root).
            \\
            \\Configuration:  /etc/weft/weft.zon
            \\Clients:        /etc/weft/clients/<name>/
            \\State & Nix:    /var/lib/weft/
            \\Runtime socket: /run/weft/weft.pipe
        ;
        pub const doc_install = "Install the weft daemon locally (requires root)";
        pub const doc_run = "Run the weft daemon in the foreground (requires root)";
        pub const doc_client = "Manage authorized daemon clients in /etc/weft/clients/";
        pub const doc_reload = "Reload /etc/weft/weft.zon and /etc/weft/clients/ without restarting tasks";
        install: struct {
            pub const doc =
                \\Install the weft daemon locally (requires root).
                \\Copies the binary to /usr/local/bin/weft, writes /etc/weft/weft.zon,
                \\hardlinks host coreutils into /var/lib/weft/bin/, registers the invoking
                \\user's client key as sudo, and configures/starts the host init service
                \\(systemd, runit, openrc, or detached background process).
                \\
                \\Examples:
                \\  sudo weft daemon install kvm-large
                \\  sudo weft daemon install kvm-large --setup-cgroups
                \\  sudo weft daemon install lxc-small-9400
            ;
            pub const doc_template = "Hyphen-separated profile: <isolate>[-<scale>][-<port>] (isolates: kvm, lxc, vz; scales: atomic, tiny, small, large)";
            pub const doc_setup_cgroups = "Automatically configure and mount cgroups v2 when isolate.cgroups is enabled";
            template: ?[]const u8 = null,
            setup_cgroups: bool = false,
        },
        run: struct {
            pub const doc =
                \\Run the weft daemon in the foreground (requires root).
                \\Loads /etc/weft/weft.zon and /etc/weft/clients/, prunes stale active task
                \\links, respawns tasks marked restart=true, and listens for client connections.
            ;
        },
        client: union(enum) {
            pub const doc =
                \\Manage authorized daemon clients in /etc/weft/clients/<name>/
                \\
                \\Directory layout per client:
                \\  key                  64-char hex Ed25519 public key
                \\  daemon/<perm>        empty marker files for daemon-wide permissions
                \\  <pattern>/<perm>     empty marker files for workspace permissions
                \\
                \\Daemon permissions:
                \\  monitor              stream host/system stats (weft remote monitor)
                \\  workspace            full access to all non-system workspaces
                \\  workspace_system     full access to all '@'-prefixed system workspaces
                \\  host_mount           allow mounting arbitrary host paths via env.mounts
                \\  templates: none, all, monitor, sudo (all daemon permissions)
                \\
                \\Workspace permissions:
                \\  task_spawn           spawn pipeline tasks
                \\  task_kill            terminate running tasks (and spawn tasks with sibling.then = .kill)
                \\  task_logs            stream task logs and poll status
                \\  task_monitor         poll live task CPU/memory usage and limits
                \\  task_restart         spawn tasks with restart = true (daemon startup respawn)
                \\  artifact_push        upload source/output artifacts
                \\  artifact_pull        download output artifacts
                \\  cache_push           upload persistent workspace caches
                \\  cache_pull           download persistent workspace caches
                \\  create               allow creating a new workspace directory on first write
                \\  templates: none, all, read (task_logs+task_monitor+artifact_pull+cache_pull),
                \\             deploy (read+task_spawn+task_restart+artifact_push+cache_push),
                \\             monitor (task_monitor), sudo (all workspace permissions)
                \\
                \\Permission specs support '+' and '-' modifiers (e.g. read+task_spawn, sudo-task_kill, +monitor).
                \\
                \\Workspace pattern syntax:
                \\  Dot-separated segments: seg[.seg ...][.] where '_' matches any single segment
                \\  and a trailing '.' matches any prefix. System workspaces start with '@' and are
                \\  only matched by patterns starting with '@'.
                \\  Examples:
                \\    foo           matches 'foo'
                \\    _             matches any single-segment workspace ('foo', 'bar')
                \\    _.            matches any non-system workspace ('foo', 'foo.bar', ...)
                \\    foo.          matches 'foo', 'foo.bar', 'foo.bar.baz'
                \\    _.baz         matches 'foo.baz', 'bar.baz'
                \\    @system._     matches '@system.foo'
                \\
                \\Examples:
                \\  weft daemon client add john <64hex_pubkey> sudo
                \\  weft daemon client add ci <64hex_pubkey> none myapp=read+task_spawn+artifact_push
                \\  weft daemon client update name=john -daemon +monitor myapp.=read old.=
                \\
                \\Manual edits (run `weft daemon reload` afterwards):
                \\  rm -r "$(weft daemon client path name=john)"                  delete client
                \\  rm -r "$(weft daemon client path name=john)/daemon"           clear daemon permissions
                \\  rm "$(weft daemon client path name=john)/myapp/task_kill"     remove one permission
                \\  touch "$(weft daemon client path name=john)/myapp/task_spawn" add one permission
            ;
            pub const doc_add = "Register a new authorized client and reload the daemon";
            pub const doc_update = "Update an existing client's name, key, or permissions";
            pub const doc_path = "Print the directory path for a client under /etc/weft/clients/";
            add: struct {
                pub const doc =
                    \\Register a new authorized client in /etc/weft/clients/<name>/ and reload the daemon.
                    \\
                    \\Daemon permissions: monitor, workspace, workspace_system, host_mount (templates: none, all, monitor, sudo).
                    \\Workspace permissions: task_spawn, task_kill, task_logs, task_monitor, task_restart,
                    \\artifact_push, artifact_pull, cache_push, cache_pull, create (templates: none, all, read, deploy, monitor, sudo).
                ;
                pub const doc_name = "Unique client name";
                pub const doc_key = "Client Ed25519 public key (64 hex chars)";
                pub const doc_daemon = "Daemon permission spec (e.g. none, monitor, sudo, workspace+monitor)";
                pub const doc_workspaces = "Workspace permission specs as <pattern>=<perms> (e.g. myapp=read+task_spawn)";

                name: []const u8,
                key: []const u8,
                daemon: []const u8 = "default",
                workspaces: [][]const u8 = &.{},
            },
            update: struct {
                pub const doc =
                    \\Update an existing client's name, key, or permissions and reload the daemon.
                    \\Permission specs support '+'/'-' modifiers against current permissions (e.g. -daemon +monitor, myapp=+task_kill).
                    \\Pass '<pattern>=' with an empty value to remove a workspace pattern directory.
                ;
                pub const doc_id = "Client identifier: name=<name> or key=<64hex>";
                pub const doc_workspace = "Workspace updates as <pattern>=<perms> (use '<pattern>=' to remove a pattern)";
                pub const doc_daemon = "Daemon permission spec to apply (supports +perm / -perm modifiers)";
                pub const doc_name = "Rename the client";
                pub const doc_key = "Replace the client's Ed25519 public key (64 hex chars)";

                id: ClientManager.ClientId,
                workspace: [][]const u8 = &.{},
                daemon: ?[]const u8 = null,
                name: ?[]const u8 = null,
                key: ?[]const u8 = null,
            },
            path: struct {
                pub const doc =
                    \\Print the directory path for a client under /etc/weft/clients/.
                    \\Useful for manual edits (rm -r, rm, touch) followed by `weft daemon reload`.
                ;
                pub const doc_id = "Client identifier: name=<name> or key=<64hex>";

                id: ClientManager.ClientId,
            },
        },
        reload: struct {
            pub const doc =
                \\Signal the running daemon over /run/weft/weft.pipe to reload
                \\/etc/weft/weft.zon and /etc/weft/clients/ without interrupting running tasks.
            ;
        },
    },

    supervised: union(enum) {
        pub const hidden = !include_daemon;
        pub const doc =
            \\Communicate with the task supervisor from inside a running task.
            \\Talks over the UNIX socket at $WEFT_SUPERVISOR_SOCK (/run/weft/supervisor.sock
            \\in mount-isolated tasks). The active weft binary is always bind-mounted at
            \\/usr/local/bin/weft inside tasks, even when host binary isolation is enabled.
        ;
        pub const doc_ready = "Notify the supervisor that a .service task is ready to serve";
        pub const doc_kill = "Ask the supervisor to terminate the current task";
        pub const doc_freeze = "Ask the supervisor to freeze (pause) the current task";
        ready: struct {
            pub const doc =
                \\Notify the supervisor that a .service task is ready.
                \\Transitions the task immediately from .running to .serving, harvests outputs,
                \\and runs deferred .sibling handling when .service.siblings = .ready.
                \\Required for services configured with .service.ready = .{ .within = N }.
            ;
        },
        kill: struct {
            pub const doc =
                \\Ask the supervisor to immediately terminate the current task and its process group.
                \\Marks the task status as .killed.
            ;
        },
        freeze: struct {
            pub const doc =
                \\Ask the supervisor to freeze (pause) the current task and its process group.
                \\Marks the task status as .frozen until resumed with SIGCONT.
            ;
        },
    },
    supervisor: union(enum) {
        pub const hidden = true;
        supervise: struct {
            workspace: []const u8,
            pipeline: []const u8,
            deployment: []const u8,
            isolate: u8,
            max_nix_downloads: u8 = 4,
            keep_nar: bool = false,
        },
        init: struct {
            workspace: []const u8,
            pipeline: []const u8,
            deployment: []const u8,
            isolate: u8,
        },
        spawn: struct {
            uid: u32,
            entry: []const u8,
            cgroup_fd: ?std.os.linux.fd_t = null,
        },
    },

    version: struct {
        pub const doc = "Display information about the weft build";
    },
    init: struct {
        pub const doc =
            \\Initialize a new weft project in the current directory.
            \\Creates weft/weft.zon, weft/.gitignore, weft/do/, and weft/cache/
            \\without overwriting existing files.
        ;
    },
    check: struct {
        pub const doc =
            \\Validate weft/weft.zon without running any tasks.
            \\Checks identifiers, input/source references, dependency cycles, duplicate
            \\outputs, remote .on constraints, script files, and required .env variables.
        ;
    },
    key: union(enum) {
        pub const doc = "Inspect or generate weft Ed25519 keys";
        @"pub": struct {
            pub const doc = "Print the client's 64-char hex public key, or derive it from a 32-byte seed file";
            pub const doc_path = "Optional path to a 32-byte seed key file, or '-' for stdin";
            path: ?[]const u8 = null,
        },
        priv: struct {
            pub const doc = "Print the client's hex private key, or derive it from a 32-byte seed file";
            pub const doc_path = "Optional path to a 32-byte seed key file, or '-' for stdin";
            path: ?[]const u8 = null,
        },

        gen: struct {
            pub const doc = "Generate a new random 32-byte Ed25519 seed and write raw bytes to stdout (refuses TTY)";
        },
    },

    do: struct {
        pub const doc =
            \\Run one or more pipeline targets in a new deployment.
            \\Target syntax: [mode:][remote.]pipeline (defaults to remote 'local', mode 'default').
            \\Modes carry over to subsequent targets (e.g. `weft do prod:db.migrate db.server`).
            \\Independent targets and dependency branches run concurrently; separate sequential
            \\stages with a standalone '-' barrier (e.g. `weft do web api - prod.deploy`).
        ;
        pub const doc_targets = "Targets as [mode:][remote.]pipeline; use standalone '-' as a stage barrier";
        pub const doc_follow = "Keep following logs for service tasks after they transition to serving";

        targets: [][]const u8 = &.{},
        follow: bool = false,
    },
    env: struct {
        pub const hidden = !include_daemon;
        pub const doc =
            \\Run a local shell or command in one or more pipeline or environment contexts.
            \\Reuses the exact same Nix packages as your local daemon (/var/lib/weft/nix/store),
            \\provisioning any missing packages via the local daemon on first use.
            \\Multiple comma-separated names are merged left-to-right (later vars override earlier).
            \\
            \\Examples:
            \\  weft env web_build
            \\  weft env bun -- bun test --watch
            \\  weft env prod:api_build,db_tools -- psql "$DATABASE_URL"
        ;
        pub const doc_env = "Comma-separated pipeline or environment names, optionally prefixed with <mode>:";
        pub const doc_cmds = "Command and arguments to run (pass after '--' if passing flags; defaults to $SHELL)";

        env: []const u8,
        cmds: [][]const u8 = &.{},
    },
    @"resume": struct {
        pub const doc =
            \\Resume an interrupted or failed deployment from weft/do/.
            \\Skips steps already marked done in deployment.zon and retries pending or failed steps.
        ;
        pub const doc_deployment = "Deployment ID or unique suffix (min 2 chars; defaults to latest)";

        deployment: ?[]const u8 = null,
    },
    artifact: union(enum) {
        pub const doc = "Transfer artifacts to and from remotes";

        pull: struct {
            pub const doc = "Fetch the specified artifact";
            pub const doc_name = "The artifact name to pull from remote";
            pub const doc_remote = "The remote to pull from, defaults to 'local'";
            pub const doc_deployment = "The deployment id to pull artifact from, default to latest deployment";

            name: []const u8,
            remote: []const u8 = "local",
            deployment: ?[]const u8 = null,
        },
        push: struct {
            pub const doc = "Push the specified artifact";
            pub const doc_name = "The artifact/source name to push to remote";
            pub const doc_remote = "The remote name to push to, defaults to 'local'";
            pub const doc_deployment = "The deployment specifier, defaults to the latest deployment.";

            name: []const u8,
            remote: []const u8 = "local",
            deployment: ?[]const u8 = null,
        },
        register: struct {
            pub const doc = "Register an artifact in a deployment and print its expected path";
            pub const doc_name = "The artifact name to register";
            pub const doc_remote = "The remote to record as holding the artifact, defaults to 'local'";
            pub const doc_deployment = "The deployment to register the artifact in, defaults to the latest deployment";

            name: []const u8,
            remote: []const u8 = "local",
            deployment: ?[]const u8 = null,
        },
        path: struct {
            pub const doc = "Print the expected path of an artifact in a deployment";
            pub const doc_name = "The artifact name";
            pub const doc_deployment = "The deployment the artifact belongs to, defaults to the latest deployment";

            name: []const u8,
            deployment: ?[]const u8 = null,
        },
    },
    cache: union(enum) {
        pub const doc = "Interact with persistent workspace caches on a remote";
        pull: struct {
            pub const doc = "Pull one or more caches from a remote into weft/cache/";
            pub const doc_source = "The remote[.cache] to pull from; omit .cache to pull all caches in weft.zon";

            source: []const u8,
        },
        push: struct {
            pub const doc = "Push one or more local caches from weft/cache/ to a remote";
            pub const doc_source = "The local remote[.cache] to push from";
            pub const doc_dest = "Optional destination remote[.cache] (defaults to source)";

            source: []const u8,
            dest: ?[]const u8 = null,
        },
        path: struct {
            pub const doc = "Print the local path where a cache is stored";
            pub const doc_source = "The remote[.cache] name; omit .cache to print the remote's cache directory";

            source: []const u8,
        },
    },
    task: union(enum) {
        pub const doc = "Perform actions on a task";

        spawn: struct {
            pub const doc = "Spawn a single pipeline in a deployment without touching its targets";
            pub const doc_step = "The target spec to spawn can be <pipeline>, <remote>.<pipeline>, or <mode>:<remote>.<pipeline>";
            pub const doc_deployment = "The deployment matcher for the deployment to spawn the pipeline in, default to the latest deployment";
            pub const doc_follow = "Keep following logs for service tasks after they transition to serving";

            step: []const u8,
            deployment: ?[]const u8 = null,
            follow: bool = false,
        },
        kill: struct {
            pub const doc = "Kill a running task in a deployment";
            pub const doc_step = "The target spec to kill: <pipeline> or <remote>.<pipeline>";
            pub const doc_deployment = "The deployment id (defaults to latest)";
            pub const doc_workspace = "The workspace name (expects a project if not specified)";

            step: []const u8,
            deployment: ?[]const u8 = null,
            workspace: ?[]const u8 = null,
        },
        logs: struct {
            pub const doc = "Stream or fetch logs for a running/completed pipeline";
            pub const doc_step = "The target spec to follow can be <pipeline> or <remote>.<pipeline>";
            pub const doc_deployment = "The deployment id to follow (defaults to latest deployment with this pipeline)";
            pub const doc_workspace = "The workspace name (expects a project if not specified)";
            pub const doc_from = "Byte offset to start streaming logs from (defaults to 0)";
            pub const doc_follow = "Keep following logs while the task is active (defaults to true; pass --no-follow to exit after draining)";

            step: []const u8,
            deployment: ?[]const u8 = null,
            workspace: ?[]const u8 = null,
            from: u64 = 0,
            follow: bool = true,
        },
        monitor: struct {
            pub const doc = "Monitor a single task on a remote";
            pub const doc_step = "The target spec to monitor can be <pipeline> or <remote>.<pipeline>";
            pub const doc_deployment = "The deployment id to monitor (defaults to latest)";
            pub const doc_workspace = "The workspace name (expects a project if not specified)";
            pub const doc_samples = "Number of samples to take";
            pub const doc_interval = "Polling interval duration (e.g. 500ms, 1s, 2s; defaults to 1s)";
            pub const doc_raw = "Output raw zoto poll responses directly to stdout";

            step: []const u8,
            deployment: ?[]const u8 = null,
            workspace: ?[]const u8 = null,
            samples: ?u32 = null,
            interval: argz.Duration = .fromMs(1000),
            raw: bool = false,
        },
    },

    remote: union(enum) {
        pub const doc =
            \\Provision, register client keys on, or monitor remote Weft hosts.
            \\Uses SSH for `install` and `register`, and the Weft wire protocol for `monitor`.
        ;
        pub const doc_register = "Register a client public key as a sudo client on a remote daemon over SSH";
        pub const doc_install = "Install weft daemon on a remote host via SSH and register the local client";
        pub const doc_monitor = "Stream live and historical host/task resource metrics from a remote daemon";

        install: struct {
            pub const doc =
                \\Install the weft daemon on a remote host via SSH and register the local client.
                \\Copies the local weft binary to /usr/local/bin/weft (or downloads from GitHub
                \\when -v is specified), runs `weft daemon install`, and registers your local
                \\client public key as sudo (user defaults to root@).
                \\
                \\Examples:
                \\  weft remote install root@195.201.10.42 kvm-small
                \\  weft remote install root@195.201.10.42 -v nightly
            ;
            pub const doc_ssh = "SSH target: [user@]{ssh_alias|domain|ip}[:port] (defaults to root@)";
            pub const doc_v = "Pull weft release from GitHub instead of uploading local binary (e.g. nightly, v0.1.0)";
            pub const doc_extra = "Extra arguments passed to `weft daemon install` on the remote (e.g. kvm-small)";

            ssh: []const u8,
            extra: [][]const u8 = &.{},
            v: ?[]const u8 = null,
        },
        monitor: struct {
            pub const doc =
                \\Stream live and historical host CPU, memory, swap, disk, network, and task
                \\metrics from a remote daemon (requires 'monitor' or 'sudo' daemon permission).
                \\
                \\Examples:
                \\  weft remote monitor prod -from -15m
                \\  weft remote monitor prod -samples 5 --raw | weft zoto decode --json
            ;
            pub const doc_remote = "Remote name from config or 'host:port' / 'ip:port' (defaults to 'local')";
            pub const doc_samples = "Number of samples to take before exiting";
            pub const doc_raw = "Output raw zoto stat frames directly to stdout";
            pub const doc_from = "Start timestamp: 'now' (default), 'earliest', '-<duration>' (e.g. -15m, -1h30m), '@<unix>', or ISO-8601 date/time";

            remote: []const u8 = "local",
            samples: ?u32 = null,
            raw: bool = false,
            from: argz.Timestamp = .now,
        },
    },

    nix: union(enum) {
        pub const doc = "Query Nix packages and store metadata";
        search: struct {
            pub const doc = "Search for a nix package via the Devbox index";
            pub const doc_query = "Package search query";

            query: []const u8,
        },
        query: struct {
            pub const doc = "List available versions and store identifiers for a package";
            pub const doc_name = "Exact package name";

            name: []const u8,
        },
        info: struct {
            pub const doc = "Fetch the narinfo of a nix package and display it as yaml";
            pub const doc_pkg = "The package id, as <hash>-<name>, or just the 32 character hash";

            pkg: []const u8,
        },
    },
    zoto: union(enum) {
        pub const hidden = !include_daemon;
        pub const doc = "Inspect, encode, and edit zoto binary files via ZOTON (Zoto Object Notation)";
        decode: struct {
            pub const doc = "Decode a zoto binary stream or file to ZOTON or newline-delimited JSON";
            pub const doc_file = "Input zoto file (default '-' for stdin)";
            pub const doc_out = "Output file (default '-' for stdout)";
            pub const doc_json = "Output newline-delimited JSON instead of ZOTON";
            file: []const u8 = "-",
            out: []const u8 = "-",
            json: bool = false,
        },
        encode: struct {
            pub const doc = "Encode a ZOTON text stream or file to zoto binary";
            pub const doc_file = "Input ZOTON file (default '-' for stdin)";
            pub const doc_out = "Output file (default '-' for stdout)";
            pub const doc_type = "Override zoto type name for all objects (otherwise read from '// zoto: <type>' header)";
            pub const doc_header = "Override whether to write the 4-byte ZOTO header";
            file: []const u8 = "-",
            out: []const u8 = "-",
            type: ?[]const u8 = null,
            header: ?bool = null,
        },
        edit: struct {
            pub const doc = "Edit a zoto binary file (or '-' for stdin->stdout) as ZOTON in $VISUAL/$EDITOR";
            pub const doc_file = "Zoto file to edit, or '-' to read from stdin and write to stdout";
            file: []const u8 = "-",
        },
    },
    plugin: plugins.Argz,
    argz_help: argz.Help("weft", Argz),
    nop: struct {
        pub const doc = "nop";
    },
};

pub fn main(minimal: std.process.Init.Minimal) !void {
    var safe_alloc = switch (builtin.mode) {
        inline .debug => std.heap.SafeAllocator.init(std.heap.page_allocator, .{
            .check_write_after_free = true,
            .stack_trace_frames = 11,
        }),
        inline .safe, .fast, .small => {},
    };
    const gpa = switch (builtin.mode) {
        inline .debug => safe_alloc.allocator(),
        inline .safe, .fast, .small => std.heap.smp_allocator,
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const alloc = arena.allocator();
    const args = try minimal.args.toSlice(alloc);

    var environ_map = try minimal.environ.createMap(gpa);
    defer environ_map.deinit();

    var threaded: std.Io.Threaded = .init(gpa, .{
        .stack_size = 2 << 20,
        .environ = minimal.environ,
    });
    defer threaded.deinit();

    const io = threaded.io();

    // avoid weird characters from showing on stdout
    if (builtin.target.os.tag == .windows)
        _ = (struct {
            extern "kernel32" fn SetConsoleOutputCP(wCodePageID: u32) callconv(.winapi) std.os.windows.BOOL;
        }).SetConsoleOutputCP(65001);

    var term = try Term.init(gpa, io);
    defer {
        _ = term.flush() catch {};
        term.deinit(gpa, io);
    }

    var cli_args = args[1..];
    if (cli_args.len > 0 and std.mem.startsWith(u8, cli_args[0], "."))
        if (domain.log.parseCliPrefix(cli_args[0])) |lvl| {
            domain.log.setLevel(lvl);
            domain.log.cli_override = true;
            cli_args = cli_args[1..];
        } else {
            log.err("Expected valid log level, got {s}", .{cli_args[0]});
            return error.InvalidLogLevel;
        };

    const parsed = argz.parse(Argz, alloc, io, cli_args) catch |err| {
        log.err("failed to parse arguments: {any}; run `weft help` for help", .{err});
        return err;
    };

    // make sure client connection subprocesses get killed when their parent exits,
    // without killing the daemon or long-lived task supervisors.
    if (builtin.target.os.tag == .linux) {
        const detach_from_parent = switch (parsed) {
            .daemon => |d| d == .run or d == .install,
            .supervisor => |s| s == .supervise,
            else => false,
        };
        if (!detach_from_parent)
            _ = std.os.linux.prctl(
                @backingInt(std.os.linux.PR.SET_PDEATHSIG),
                @backingInt(std.os.linux.SIG.TERM),
                0,
                0,
                0,
            );
    }

    switch (parsed) {
        .version => term.println("{s}", .{version_desc}),

        .daemon => |d| if (include_daemon) switch (d) {
            .install => |i| {
                try DaemonInstall.install(gpa, io, &environ_map, i.template, i.setup_cgroups);
            },
            .run => {
                try Daemon.start(gpa, io);
            },
            .client => |c| switch (c) {
                .add => |a| try ClientManager.add(gpa, io, a.name, a.key, a.daemon, a.workspaces),
                .update => |u| try ClientManager.update(gpa, io, u.id, u.name, u.key, u.daemon, u.workspace),
                .path => |p| {
                    const cpath = try ClientManager.clientPath(gpa, io, p.id);
                    defer gpa.free(cpath);
                    term.println("{s}", .{cpath});
                },
            },
            .reload => {
                clinternal.reload(io);
            },
        } else unreachable,
        .supervised => |s| if (include_daemon)
            return try supervisor.supervised.request(io, &environ_map, switch (s) {
                .ready => .ready,
                .kill => .kill,
                .freeze => .freeze,
            }),
        .supervisor => |s| if (include_daemon) switch (s) {
            .supervise => |a| {
                const task: Task = .{ .id = .{
                    .workspace = a.workspace,
                    .deployment = try .parse(a.deployment),
                    .pipeline = a.pipeline,
                } };
                const isolate: DaemonInstall.Isolate = @fromBackingInt(a.isolate);
                return supervisor.supervise.doSupervise(gpa, io, task, isolate, a.max_nix_downloads, a.keep_nar);
            },
            .init => |a| {
                const task: Task = .{ .id = .{
                    .workspace = a.workspace,
                    .deployment = try .parse(a.deployment),
                    .pipeline = a.pipeline,
                } };
                const isolate: DaemonInstall.Isolate = @fromBackingInt(a.isolate);
                return supervisor.init.doInit(gpa, io, task, isolate);
            },
            .spawn => |a| {
                return supervisor.spawn.doSpawn(gpa, io, a.uid, a.entry, a.cgroup_fd, &environ_map);
            },
        },
        .init => try cmd_init.run(gpa, io),
        .check => {
            const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
            defer project_dir.close(io);
            const project = try Project.openLeaky(alloc, io, project_dir);
            var inst = try errs.swallow(ClientInstall.init(gpa, alloc, io, &environ_map));

            try cmd_check.run(gpa, io, project, if (inst) |*i| i else null);
        },
        .do => |cmd| {
            var targets: std.ArrayList(Step) = try .initCapacity(gpa, cmd.targets.len);
            defer targets.deinit(gpa);
            var last_mode: []const u8 = "default";
            var pending_barrier = false;
            for (cmd.targets) |name| {
                if (std.mem.eql(u8, name, "-")) {
                    pending_barrier = true;
                    continue;
                }
                var tgt = try Step.parseTarget(name, last_mode);
                tgt.barrier = pending_barrier;
                pending_barrier = false;
                last_mode = tgt.mode;
                targets.appendAssumeCapacity(tgt);
            }

            const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
            const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer project_dir.close(io);
            const project = try Project.openLeaky(alloc, io, project_dir);

            return cmd_do.run(gpa, io, &term, project, installation, .{
                .start = .{
                    .targets = targets.items,
                },
            }, cmd.follow, &environ_map);
        },
        .env => |cmd| if (include_daemon) {
            const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
            const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer project_dir.close(io);
            const project = try Project.openLeaky(alloc, io, project_dir);

            return cmd_env.run(
                gpa,
                io,
                &term,
                project,
                installation,
                cmd.env,
                cmd.cmds,
                &environ_map,
            );
        },
        .@"resume" => |cmd| {
            const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
            const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer project_dir.close(io);
            const project = try Project.openLeaky(alloc, io, project_dir);

            const resume_id = if (cmd.deployment) |dep_arg|
                project.findDeploymentId(io, dep_arg) catch |err| switch (err) {
                    error.DeploymentNotFound, error.AmbiguousDeploymentId, error.QueryTooShort => {
                        log.err("deployment '{s}' not found or ambiguous", .{dep_arg});
                        return error.InvalidDeploymentId;
                    },
                    else => return err,
                }
            else
                try project.latestDeploymentId(io) orelse {
                    log.err("no deployments found in weft/do", .{});
                    return error.NoDeployments;
                };

            return cmd_do.run(gpa, io, &term, project, installation, .{ .retry = resume_id }, false, &environ_map);
        },
        .artifact => |cmd| {
            const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
            const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer project_dir.close(io);
            const project = try Project.openLeaky(alloc, io, project_dir);

            return switch (cmd) {
                .pull => |c| cmd_artifact.run(
                    gpa,
                    io,
                    &term,
                    project,
                    installation,
                    .pull,
                    c.name,
                    c.remote,
                    c.deployment,
                    &environ_map,
                ),
                .push => |c| cmd_artifact.run(
                    gpa,
                    io,
                    &term,
                    project,
                    installation,
                    .push,
                    c.name,
                    c.remote,
                    c.deployment,
                    &environ_map,
                ),
                .register => |c| cmd_artifact.register(
                    gpa,
                    io,
                    &term,
                    project,
                    c.name,
                    c.remote,
                    c.deployment,
                ),
                .path => |c| cmd_artifact.path(
                    gpa,
                    io,
                    &term,
                    project,
                    c.name,
                    c.deployment,
                ),
            };
        },
        .cache => |cmd| {
            const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
            const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer project_dir.close(io);
            const project = try Project.openLeaky(alloc, io, project_dir);
            const config = try project.getConfigLeaky(alloc, io);
            try switch (cmd) {
                .pull => |c| cmd_cache.pull(
                    gpa,
                    io,
                    &term,
                    project,
                    config,
                    installation,
                    c.source,
                    &environ_map,
                ),
                .push => |c| cmd_cache.push(
                    gpa,
                    io,
                    &term,
                    project,
                    config,
                    installation,
                    c.source,
                    c.dest,
                    &environ_map,
                ),
                .path => |c| cmd_cache.path(
                    gpa,
                    io,
                    &term,
                    project,
                    c.source,
                ),
            };
        },
        .task => |cmd| switch (cmd) {
            .spawn => |s| {
                const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
                const project_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
                defer project_dir.close(io);
                const project = try Project.openLeaky(alloc, io, project_dir);

                const target: Step = Step.parseTarget(s.step, "default") catch |e| {
                    log.err("Invalid target: {any}: '{s}':", .{ e, s.step });
                    return e;
                };

                return cmd_task.spawn(
                    gpa,
                    io,
                    &term,
                    project,
                    installation,
                    target,

                    s.deployment,
                    s.follow,
                    &environ_map,
                );
            },
            .kill => |k| {
                const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
                const project = try errs.swallow(Project.openLeaky(alloc, io, .cwd()));

                const target: Step = Step.parseTarget(k.step, "default") catch |e| {
                    log.err("Invalid target: {any}: '{s}':", .{ e, k.step });
                    return e;
                };

                return try cmd_task.kill(gpa, io, project, installation, target, k.deployment, k.workspace, &environ_map);
            },
            .logs => |l| {
                const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
                const project = try errs.swallow(Project.openLeaky(alloc, io, .cwd()));

                const target: Step = Step.parseTarget(l.step, "default") catch |e| {
                    log.err("Invalid target: {any}: '{s}':", .{ e, l.step });
                    return e;
                };

                return try cmd_task.logs(gpa, io, &term, project, installation, target, l.deployment, l.workspace, l.from, l.follow, &environ_map);
            },
            .monitor => |m| {
                const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
                const project = try errs.swallow(Project.openLeaky(alloc, io, .cwd()));

                const target: Step = Step.parseTarget(m.step, "default") catch |e| {
                    log.err("Invalid target: {any}: '{s}':", .{ e, m.step });
                    return e;
                };

                return try cmd_task.monitor(
                    gpa,
                    io,
                    &term,
                    project,
                    installation,
                    target,
                    m.deployment,
                    m.workspace,
                    m.samples,
                    m.interval,
                    m.raw,
                    &environ_map,
                );
            },
        },
        .remote => |r| switch (r) {
            .install => |inst_arg| {
                return try cmd_remote.install(
                    gpa,
                    io,
                    inst_arg.ssh,
                    inst_arg.v,
                    inst_arg.extra,
                );
            },
            .monitor => |cmd| {
                const remote_name = cmd.remote;
                const installation: ClientInstall = try .init(gpa, alloc, io, &environ_map);
                const project = try errs.swallow(Project.openLeaky(alloc, io, .cwd()));
                const config = if (project) |p|
                    try errs.ignore(p.getConfigLeaky(alloc, io), error{ConfigNotFound})
                else
                    null;

                const remote = remote: {
                    if (Step.isValidName(cmd.remote)) {
                        const remotes = try Remote.resolveRemotesLeaky(gpa, alloc, io, config, installation, project);
                        for (remotes) |remote|
                            if (std.mem.eql(u8, remote.name, cmd.remote))
                                break :remote remote;
                    } else break :remote Remote{
                        .name = "weft",
                        .address = try .resolveLeaky(gpa, alloc, io, cmd.remote, installation, project),
                        .groups = "",
                    };

                    log.err("Remote '{s}' not found", .{remote_name});
                    return error.RemoteNotFound;
                };
                return try cmd_remote.monitor(
                    gpa,
                    io,
                    &term,
                    installation,
                    remote,
                    cmd.from,
                    cmd.samples,
                    cmd.raw,
                );
            },
        },
        .key => |k| {
            switch (k) {
                .@"pub", .priv => {
                    const path = switch (k) {
                        .@"pub" => |p| p.path,
                        .priv => |p| p.path,
                        else => unreachable,
                    };
                    const identity: Identity = if (path) |f|
                        if (std.mem.eql(u8, f, "-")) blk: {
                            var buf: [1 << 6]u8 = undefined;
                            var seed: [32]u8 = undefined;
                            var reader = std.Io.File.stdin().reader(io, &buf);
                            try reader.interface.readSliceAll(&seed);
                            if (try reader.interface.discard(.unlimited) > 0)
                                return error.InvalidSecretKeyLength;
                            break :blk try .fromSeed(seed);
                        } else try .read(io, .cwd(), f, true)
                    else
                        (try ClientInstall.init(gpa, alloc, io, &environ_map)).identity;

                    switch (k) {
                        .@"pub" => {
                            const hex = std.fmt.bytesToHex(identity.publicKey(), .upper);
                            term.print("{s}", .{&hex});
                        },
                        .priv => {
                            const hex = std.fmt.bytesToHex(identity.privateKey(), .upper);
                            term.print("{s}", .{&hex});
                        },
                        else => unreachable,
                    }
                    return;
                },

                .gen => {
                    if (term.is_tty) {
                        log.err("refusing to write raw key bytes to a TTY; redirect stdout to a file or pipe", .{});
                        return error.RefusingTty;
                    }
                    const identity: Identity = try .generate(io);
                    try term.writer().writeAll(&identity.seed);
                    try term.flush();
                    return;
                },
            }
        },
        .nix => |n| switch (n) {
            .search => |s| {
                var client: std.http.Client = .{
                    .allocator = gpa,
                    .io = io,
                };
                defer client.deinit();
                const res = try nix.devbox.search(gpa, &client, s.query, .{});
                defer res.deinit();
                for (res.value.results) |r| {
                    term.println("- name: {s}", .{r.name});
                    if (r.summary) |summary|
                        if (summary.len > 0)
                            term.println("  summary: {s}", .{summary});
                }
            },
            .query => |q| {
                var client: std.http.Client = .{
                    .allocator = gpa,
                    .io = io,
                };
                defer client.deinit();

                const res = nix.devbox.queryPackage(gpa, &client, q.name) catch |err| {
                    if (err == error.PackageNotFound)
                        log.err("package '{s}' not found on devbox", .{q.name});
                    return err;
                };
                defer res.deinit();
                const pkg = res.value;

                term.println("name: {s}\nsummary: {?s}\nhomepage: {?s}\nlicense: {?s}\nreleases:", .{
                    pkg.name, pkg.summary, pkg.homepage_url, pkg.license,
                });
                const system = nix.devbox.current.system;
                for (pkg.releases) |r| {
                    const date = r.last_updated orelse "";
                    term.println("  {s}: # {s}", .{ r.version, date[0..@min(date.len, 10)] });
                    for (r.platforms) |p| {
                        const is_current = std.mem.eql(u8, system, p.system);
                        term.println("    {s}:{s}", .{ p.system, if (is_current) " # current" else "" });
                        for (p.outputs orelse &.{}) |o|
                            term.println("      {s}: {s}", .{ o.name, o.basename() });
                    }
                }
            },
            .info => |i| {
                var size_buf: [32]u8 = undefined;
                if (i.pkg.len < 32) {
                    log.err("invalid package id '{s}': expected at least a 32 character hash", .{i.pkg});
                    return error.InvalidHash;
                }
                var client: std.http.Client = .{
                    .allocator = gpa,
                    .io = io,
                };
                defer client.deinit();

                var info = nix.NarInfo.fetch(
                    gpa,
                    &client,
                    i.pkg[0..32],
                ) catch |err| {
                    if (err == error.InvalidHttpResponse)
                        log.err("no narinfo found for '{s}' on cache.nixos.org", .{i.pkg[0..32]});
                    return err;
                };
                defer info.deinit(gpa);

                term.println("store_path: \"{s}\"", .{info.store_path});
                term.println("url: \"{s}\"", .{info.url});
                term.println("compression: \"{s}\"", .{info.compression});
                if (info.file_hash) |h|
                    term.println("file_hash: \"{s}\"", .{h});
                term.println("file_size: {d} # {s}", .{ info.file_size, sizes.formatBytes(&size_buf, info.file_size) catch "" });
                term.println("nar_hash: \"{s}\"", .{info.nar_hash});
                term.println("nar_size: {d} # {s}", .{ info.nar_size, sizes.formatBytes(&size_buf, info.nar_size) catch "" });
                if (info.deriver) |d|
                    term.println("deriver: \"{s}\"", .{d});
                term.println("references:", .{});
                var deps = info.iterReferences();
                while (deps.next()) |dep|
                    if (dep.len > 0)
                        term.println("  - \"{s}\"", .{dep});
                if (info.sig) |sig|
                    term.println("sig: \"{s}\"", .{sig});
            },
        },
        .zoto => |z| if (include_daemon) switch (z) {
            .decode => |d| try cmd_zoto.runDecode(
                gpa,
                io,
                d.file,
                d.out,
                if (d.json)
                    .json
                else
                    .zoton,
            ),
            .encode => |e| try cmd_zoto.runEncode(
                gpa,
                io,
                e.file,
                e.out,
                e.type,
                e.header,
            ),
            .edit => |e| try cmd_zoto.runEdit(
                gpa,
                io,
                e.file,
                &environ_map,
            ),
        },
        .plugin => |p| if (include_daemon) try plugins.handle(gpa, io, p),
        .argz_help => |cmd| cmd.handle(),
        .nop => {},
    }
}
