const std = @import("std");

const log = std.log.scoped(.paths);

pub const weft_lib = "/var/lib/weft/";
pub const weft_config = "/etc/weft/";
pub const weft_run = "/run/weft/";

pub const weft_world = weft_lib ++ "worlds/";
pub const weft_world_lock = weft_world ++ ".lock";
/// fmt: uuid
pub const weft_world_exe = weft_world ++ "weft.{s}";
pub const weft_world_exe_prefix = std.fmt.comptimePrint(weft_world_exe, .{""});

pub const weft_workspace = weft_lib ++ "workspace/";
pub const weft_tmp = weft_lib ++ "tmp/";
pub const weft_bin = weft_lib ++ "bin/";
pub const weft_nix = weft_lib ++ "nix/";

pub const weft_pid = weft_run ++ "pid";
pub const weft_log = "/var/log/weft.log";

pub const weft_config_file = weft_config ++ "weft.zon";
pub const weft_config_plugins = weft_config ++ "plugin/";
/// fmt: plugin
pub const weft_config_plugin = weft_config_plugins ++ "{s}/";
/// fmt: plugin
pub const weft_config_plugin_file = weft_config_plugin ++ "config.zon";

pub const weft_config_clients = weft_config ++ "clients/";
/// {client}
pub const weft_config_client = weft_config_clients ++ "{s}/";
/// {client}
pub const weft_config_client_key = weft_config_client ++ "key";
/// {client}
pub const weft_config_client_daemon = weft_config_client ++ "daemon/";
/// {client} {workspace}
pub const weft_config_client_workspace = weft_config_client ++ "{s}/";

/// UID monilithic counter, and lock.
pub const weft_workspace_uid = weft_workspace ++ "uid";

pub const weft_active = weft_lib ++ "active/";

/// fmt: Task.Id
pub const weft_active_link = weft_active ++ "{f}";

pub const weft_socket = weft_run ++ "weft.pipe";

pub const weft_nix_store = weft_nix ++ "store/";
pub const weft_nix_store_lock = weft_nix_store ++ ".lock";
pub const weft_nix_nar = weft_nix ++ "nar/";
pub const weft_nix_narinfo = weft_nix ++ "narinfo/";
/// fmt: package hash
pub const weft_nix_narinfo_file = weft_nix_narinfo ++ "{s}.narinfo";

/// fmt: workspace
pub const workspace = weft_workspace ++ "{s}/";
/// fmt: workspace (Persistent UID assignment for chown)
pub const workspace_uid = workspace ++ "uid";
/// fmt: workspace (Bound to /home/{workspace})
pub const workspace_home = workspace ++ "home/";
// fmt: workspace
pub const workspace_scratch = workspace ++ "scratch/";

pub const workspace_keep = workspace ++ "keep/";

/// fmt: workspace, artifact, deployment
pub const artifact = workspace ++ "artifact/{s}/{f}/";
//BUG: This will lead to errors if the same artifact is uploaded twice.
/// fmt: workspace, artifact, deployment
pub const artifact_tmp = workspace ++ "artifact/{s}/tmp.{f}/";

/// fmt: workspace, pipeline, deployment (Persistent task record)
pub const task = workspace ++ "task/{s}/{f}/";
/// fmt: workspace, pipeline, deployment (Serialized Task.Spec)
pub const task_spec = task ++ "spec";
/// fmt: workspace, pipeline, deployment (Executable world age uuid)
pub const task_world_age = task ++ "world";
/// fmt: workspace, pipeline, deployment (Combined stdout/stderr)
pub const task_log = task ++ "log";
/// fmt: workspace, pipeline, deployment (pending/running/success/failed[ status])
pub const task_status = task ++ "status";
/// fmt: workspace, pipeline, deployment (Supervisor exclusive flock)
pub const task_lock = task ++ "lock";
///fmt: workspace, pipeline, duployment
pub const task_id_string = "{s}-{s}-{f}";

/// fmt: workspace, keep
pub const keep = workspace_keep ++ "{s}/";

/// fmt: workspace
pub const workspace_run = weft_run ++ "{s}/";
/// fmt: workspace, pipeline
pub const tasks_run_parent = workspace_run ++ "{s}/";
/// fmt: workspace, pipeline, deployment (Scratch space for running task)
pub const task_run = workspace_run ++ "{s}/{f}/";
/// fmt: workspace, pipeline, deployment (FIFO for stdin)
pub const task_run_in = task_run ++ "in";
/// fmt: workspace, pipeline, deployment (Supervisor's host PID)
pub const task_run_pid = task_run ++ "pid";
/// fmt: workspace, pipeline, deployment (Task-to-supervisor Unix socket)
pub const task_run_sock = task_run ++ "supervisor.sock";
/// fmt: workspace, pipeline, deployment (Empty mount point for sandbox tmpfs)
pub const task_run_root = task_run ++ "root/";
/// fmt: workspace, pipeline, deployment (The executable script inside the sandbox)
pub const task_run_root_script = task_run_root ++ "script";

/// fmt: workspace, pipeline, deployment
pub const scratch = workspace_scratch ++ "{s}/{f}/";
/// fmt: workspace, pipeline, deployment
pub const scratch_cwd = scratch ++ "cwd/";
/// fmt: workspace, pipeline, deployment
pub const scratch_outputs = scratch ++ "out/";
/// fmt: workspace, pipeline, deployment, output
pub const scratch_output = scratch ++ "out/{s}/";

// fmt: plugin
pub const weft_workspace_plugin = weft_workspace ++ "@plugin.{s}/";
pub const weft_plugin = weft_lib ++ "plugin/";

/// fmt: plugin
pub const plugin = weft_plugin ++ "{s}/";
/// fmt: plugin
pub const plugin_run = plugin ++ "run";
/// fmt: plugin
pub const plugin_state = plugin ++ "state/";

pub fn ensureDirs(io: std.Io) !void {
    const sys_paths = [_][]const u8{
        weft_lib,
        weft_config,
        weft_config_clients,
        weft_run,
        weft_workspace,
        weft_active,
        weft_bin,
        weft_nix_nar,
        weft_nix_store,
        weft_nix_narinfo,
        weft_world,
        weft_plugin,
        "/nix/store",
    };
    inline for (sys_paths) |p|
        std.Io.Dir.cwd().createDirPath(io, p) catch |err|
            if (err == error.NotDir)
                log.warn("Not a directory: {s}", .{p})
            else
                return err;
}
