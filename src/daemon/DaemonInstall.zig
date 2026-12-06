const std = @import("std");

const ClientInstall = @import("../client/ClientInstall.zig");
const Deployment = @import("../client/Deployment.zig");
const domain = @import("../domain/domain.zig");
const read_only_user_permissions = domain.read_only_user_permissions;
const log = @import("../domain/log.zig").log;
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Compermit = @import("../util/compermit.zig").Compermit;
const Glob = @import("../util/Glob.zig");
const zoto = @import("../util/zoto.zig");
const zoton = @import("../util/zoton.zig");
const Crypt = @import("../wire/Crypt.zig");

pub const WorkspacePermissions = Compermit(enum(u16) {
    task_spawn,
    task_kill,
    task_logs,
    task_monitor,

    artifact_push,
    artifact_pull,

    cache_push,
    cache_pull,

    workspace_create,
}, struct {
    pub const read = &.{ .task_logs, .task_monitor, .artifact_pull, .cache_pull };
    pub const ci = &.{ .task_spawn, .task_logs, .task_monitor, .artifact_push, .artifact_pull, .cache_push, .cache_pull };
    pub const deploy = &.{ .task_spawn, .task_kill, .task_logs, .task_monitor, .artifact_push, .artifact_pull, .cache_push, .cache_pull };
}, struct {
    pub const sudo = &.{};
});

pub const DaemonPermissions = Compermit(enum(u8) {
    system_monitor,
    workspace_create,
    workspace_all,
    workspace_system,
}, struct {
    pub const monitor = &.{.system_monitor};
}, struct {
    pub const sudo = &.{};
});

pub const WorkspaceRule = struct {
    pattern: []const u8,
    permissions: WorkspacePermissions,

    pub fn matches(self: @This(), workspace: []const u8) bool {
        return if (workspace.len > 0 and workspace[0] == '@' and (self.pattern.len == 0 or self.pattern[0] != '@'))
            false
        else
            Glob.parse(self.pattern, null).match(workspace, false);
    }
};

pub const Client = struct {
    name: []const u8,
    key: Crypt.Key,
    disabled: bool = false,
    expires: ?std.Io.Timestamp = null,

    daemon: DaemonPermissions = .none,
    workspaces: []const WorkspaceRule = &.{},

    pub fn is_active(self: @This(), now: std.Io.Timestamp) bool {
        return if (self.disabled)
            false
        else if (self.expires) |exp|
            now.nanoseconds < exp.nanoseconds
        else
            true;
    }

    pub fn perms_for(self: @This(), workspace: []const u8) WorkspacePermissions {
        const is_system = workspace.len > 0 and workspace[0] == '@';
        return if (self.daemon.has_literal(.workspace_all) and (!is_system or self.daemon.has_literal(.workspace_system)))
            .all
        else for (self.workspaces) |rule| {
            if (rule.matches(workspace))
                break rule.permissions;
        } else .none;
    }
};

pub const Clients = struct {
    items: []const Client = &.{},

    pub fn find_by_name(self: @This(), name: []const u8) ?*const Client {
        return for (self.items) |*c| {
            if (std.mem.eql(u8, c.name, name))
                break c;
        } else null;
    }

    pub fn find_by_key(self: @This(), key: Crypt.Key, now: std.Io.Timestamp) ?*const Client {
        var found: ?*const Client = null;
        for (self.items) |*c|
            if (std.crypto.timing_safe.eql([32]u8, c.key.bytes, key.bytes) and c.is_active(now)) {
                found = c;
            };
        return found;
    }
};

pub const client_versions = .{
    Clients,
};

pub const Isolate = bitpack struct(u8) {
    cgroups: bool,
    mount: bool,
    pid: bool,
    net: bool,
    bin: bool = false,
    __pad: u3 = 0,

    pub const templates = [_]struct { []const u8, @This() }{
        .{ "kvm", .{ .cgroups = true, .mount = true, .pid = true, .net = true } },
        .{ "lxc", .{ .cgroups = false, .mount = true, .pid = true, .net = true } },
        .{ "vz", .{ .cgroups = false, .mount = false, .pid = false, .net = false } },
    };
    pub fn template(name: []const u8) ?@This() {
        return inline for (templates) |t| {
            if (std.mem.eql(u8, t.@"0", name))
                break t.@"1";
        } else null;
    }
    pub const default = template("kvm") orelse unreachable;
};

pub const Scale = struct {
    max_workers: u8,
    compress: bool,
    decompress: bool,

    pub const templates = [_]struct { []const u8, @This() }{
        .{ "atomic", .{ .max_workers = 1, .compress = false, .decompress = false } },
        .{ "tiny", .{ .max_workers = 2, .compress = false, .decompress = false } },
        .{ "small", .{ .max_workers = 8, .compress = false, .decompress = true } },
        .{ "large", .{ .max_workers = 32, .compress = true, .decompress = true } },
    };
    pub fn template(name: []const u8) ?@This() {
        return inline for (templates) |t| {
            if (std.mem.eql(u8, t.@"0", name))
                break t.@"1";
        } else null;
    }
    pub const default = template("small") orelse unreachable;
};

pub const Config = struct {
    port: u16 = 9338,
    isolate: Isolate = .default,
    scale: Scale = .default,

    pub fn from_template(spec: ?[]const u8) !@This() {
        var cfg: @This() = .{};
        const s = spec orelse return cfg;
        var it = std.mem.splitScalar(u8, s, '-');
        while (it.next()) |part| {
            if (part.len == 0)
                continue;
            if (Isolate.template(part)) |iso|
                cfg.isolate = iso
            else if (Scale.template(part)) |sc|
                cfg.scale = sc
            else if (std.fmt.parseInt(u16, part, 10) catch null) |p|
                cfg.port = p
            else {
                log(
                    .config,
                    .err,
                    "unknown template component '{s}'. Valid isolates: kvm, lxc, vz. Valid scales: atomic, tiny, small, large. Or a valid u16 port number",
                    .{part},
                );
                return error.TemplateNotFound;
            }
        }
        return cfg;
    }
};

pub fn init(_: std.Io) !@This() {
    return .{};
}

pub const InitSystem = enum {
    systemd,
    runit,
    openrc,
    none,

    pub fn detect(io: std.Io) !?@This() {
        const cwd = std.Io.Dir.cwd();
        if (cwd.access(io, "/run/systemd/system", .{})) |_|
            return .systemd
        else |e| if (e != error.FileNotFound)
            return .systemd;

        if (cwd.access(io, "/run/runit/runsvdir", .{})) |_|
            return .runit
        else |e| if (e != error.FileNotFound)
            return .runit;

        if (cwd.access(io, "/run/openrc", .{})) |_|
            return .openrc
        else |e| if (e != error.FileNotFound)
            return .openrc;

        return .none;
    }

    pub fn stop(self: @This(), io: std.Io, svc: []const u8) !void {
        const cmd: []const []const u8 = switch (self) {
            .systemd => &.{ "systemctl", "stop", svc },
            .runit => &.{ "sv", "stop", svc },
            .openrc => &.{ "rc-service", svc, "stop" },
            .none => {
                var buf: [32]u8 = undefined;
                const pid_content = std.Io.Dir.cwd().readFile(
                    io,
                    paths.weft_pid,
                    &buf,
                ) catch |e|
                    return if (e != error.FileNotFound)
                        e;
                const pid = std.fmt.parseInt(i32, std.mem.trim(u8, pid_content, " \n\r\t"), 10) catch return;
                _ = std.os.linux.kill(pid, .TERM);
                std.Io.Dir.cwd().deleteFile(io, paths.weft_pid) catch {};
                return;
            },
        };
        _ = try _do(io, cmd);
    }
    pub fn start(self: @This(), io: std.Io, svc: []const u8) !void {
        const cmd: []const []const u8 = switch (self) {
            .systemd => &.{ "systemctl", "start", svc },
            .runit => &.{ "sv", "start", svc },
            .openrc => &.{ "rc-service", svc, "start" },
            .none => {
                try domain.spawn_detach(io, .{
                    .argv = &.{ "sh", "-c", "nohup " ++ paths.weft_binary ++ " daemon run &!" },
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                });
                return;
            },
        };
        _ = try _do(io, cmd);
    }
    pub fn restart(self: @This(), io: std.Io, svc: []const u8) !void {
        const cmd: []const []const u8 = switch (self) {
            .systemd => &.{ "systemctl", "restart", svc },
            .runit => &.{ "sv", "restart", svc },
            .openrc => &.{ "rc-service", svc, "restart" },
            .none => {
                try self.stop(io, svc);
                try self.start(io, svc);
                return;
            },
        };
        _ = try _do(io, cmd);
    }
    pub fn _do(io: std.Io, cmd: []const []const u8) !std.process.Child.Term {
        var child = try std.process.spawn(io, .{
            .argv = cmd,
        });
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) {
            log(.init_system_manager, .err, "Error spawning task: {any}", .{term});
            return error.CallFailed;
        }
        return term;
    }
    pub fn setup_weft_svc(self: @This(), io: std.Io) !void {
        const cwd: std.Io.Dir = .cwd();
        switch (self) {
            .systemd => {
                try cwd.writeFile(io, .{
                    .data =
                    \\[Unit]
                    \\Description=Weft daemon
                    \\After=network.target
                    \\
                    \\[Service]
                    \\Type=simple
                    \\ExecStart=/usr/local/bin/weft daemon run
                    \\Restart=always
                    \\User=root
                    \\WorkingDirectory=/var/lib/weft
                    \\RuntimeDirectory=weft
                    \\RuntimeDirectoryMode=0700
                    \\
                    \\[Install]
                    \\WantedBy=multi-user.target
                    ,
                    .sub_path = "/etc/systemd/system/weft.service",
                });

                _ = try _do(io, &.{ "systemctl", "daemon-reload" });
                _ = try _do(io, &.{ "systemctl", "enable", "weft.service" });
                _ = try _do(io, &.{ "systemctl", "restart", "weft.service" });
            },
            .runit => {
                log(.init_system, .info, "Creating sv folder", .{});
                try cwd.createDirPath(io, "/etc/sv/weft");
                try cwd.writeFile(io, .{ .data =
                    \\#!/usr/bin/sh
                    \\exec 2>&1
                    \\/usr/local/bin/weft daemon run
                , .sub_path = "/etc/sv/weft/run", .flags = .{
                    .permissions = .executable_file,
                } });
                const already_supervised = if (cwd.access(io, "/etc/sv/weft/supervise/ok", .{})) |_| true else |_| false;
                cwd.symLink(
                    io,
                    "/etc/sv/weft",
                    "/var/service/weft",
                    .{ .is_directory = true },
                ) catch |err| if (err != error.PathAlreadyExists)
                    return err;

                var waited: usize = 0;
                while (waited < 5) : (waited += 1) {
                    if (cwd.access(io, "/etc/sv/weft/supervise/ok", .{})) |_|
                        break
                    else |err| if (err == error.Canceled)
                        return err
                    else
                        try io.sleep(.fromSeconds(1), .awake);
                }
                const word = if (already_supervised)
                    "restart"
                else
                    "up";

                _ = try _do(io, &.{ "sv", word, "weft" });
            },
            .openrc => {
                try std.Io.Dir.cwd().writeFile(
                    io,
                    .{
                        .data = std.fmt.comptimePrint(
                            \\#!/sbin/openrc-run
                            \\name="weft"
                            \\command="{s}"
                            \\command_args="daemon run"
                            \\command_background="yes"
                            \\pidfile="{s}"
                        , .{ paths.weft_binary, paths.weft_pid }),

                        .sub_path = "/etc/init.d/weft",
                        .flags = .{
                            .permissions = .executable_file,
                        },
                    },
                );
                _ = try _do(io, &.{ "rc-update", "add", "weft", "default" });
                try self.restart(io, "weft");
            },
            .none => try self.start(io, "weft"),
        }
    }
};

pub fn install(gpa: std.mem.Allocator, io: std.Io, template: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    const pid1: InitSystem = try InitSystem.detect(io) orelse {
        log(.daemon_install, .err, "No supported init system found", .{});
        return error.NoInitSystemFound;
    };

    const should_stop = if (pid1 == .systemd)
        if (cwd.access(io, "/etc/systemd/system/weft.service", .{})) |_| true else |_| false
    else
        true;

    if (should_stop)
        pid1.stop(io, "weft") catch |err|
            log(.daemon_install, .info, "Could not stop existing service: {any}", .{err});

    install_exe: {
        const exe_path = try std.process.executablePathAlloc(io, alloc);

        if (!std.mem.eql(u8, exe_path, paths.weft_binary))
            try cwd.copyFile(exe_path, cwd, paths.weft_binary, io, .{});

        break :install_exe;
    }

    log(.daemon_install, .debug, "installed binary to {s}", .{paths.weft_binary});

    write_config: {
        var config = try Config.from_template(template);

        if (read_config(alloc, io)) |c| {
            config.port = c.port;
        } else |_| {}

        try cwd.createDirPath(io, paths.weft_config);

        var config_file = try cwd.createFileAtomic(io, paths.weft_config_file, .{
            .permissions = read_only_user_permissions,
            .replace = true,
        });

        var write_buffer: [4 << 10]u8 = undefined;
        var config_writer = config_file.file.writer(io, &write_buffer);

        try zoton.serialize(&config_writer.interface, Config, config);
        try config_writer.interface.flush();

        try config_file.replace(io);
        log(.daemon_install, .info, "wrote daemon config to {s} (isolate: cgroups={}, mount={}, pid={}, net={}, bin={}; scale: max_workers={d})", .{
            paths.weft_config_file,
            config.isolate.cgroups,
            config.isolate.mount,
            config.isolate.pid,
            config.isolate.net,
            config.isolate.bin,
            config.scale.max_workers,
        });
        break :write_config;
    }
    try paths.ensure_dirs(io);
    log(.daemon_install, .info, "configuring service with init system: {s}", .{@tagName(pid1)});
    try pid1.setup_weft_svc(io);
    try setup_bin(gpa, io);
    log(.daemon_install, .info, "weft daemon successfully installed and started", .{});
}

const allowed_tools =
    "sh,bash,dash,cat,cp,mv,rm,mkdir,rmdir,touch,chmod,chown,chgrp,ln,ls,readlink,realpath," ++
    "basename,dirname,mktemp,stat,sync,pwd,df,du,head,tail,sort,uniq,wc,cut,tr,tee,paste,split," ++
    "fold,fmt,nl,comm,csplit,join,expand,unexpand,od,tac,rev,md5sum,sha1sum,sha224sum," ++
    "sha256sum,sha384sum,sha512sum,b2sum,base64,base32,cksum,echo,printf,test,[,true,false," ++
    "sleep,env,printenv,date,uname,which,id,whoami,groups,timeout,kill,yes,nohup,expr,seq,grep," ++
    "egrep,fgrep,sed,awk,gawk,find,xargs,tar,gzip,gunzip,zcat,bzip2,bunzip2,bzcat,xz,unxz," ++
    "xzcat,zstd,unzstd,zip,unzip,diff,diff3,patch,cmp,file,weft";

pub fn setup_bin(gpa: std.mem.Allocator, io: std.Io) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    var bin_dir: std.Io.Dir = try cwd.openDir(io, paths.weft_bin, .{});
    defer bin_dir.close(io);

    var tools = std.mem.splitScalar(u8, allowed_tools, ',');
    while (tools.next()) |tool| {
        if (bin_dir.access(io, tool, .{ .follow_symlinks = false })) |_| {
            continue;
        } else |_| {}

        const target = if (cwd.access(io, try alloc.print("/bin/{s}", .{tool}), .{})) |_|
            try alloc.print("/bin/{s}", .{tool})
        else |_| if (cwd.access(io, try alloc.print("/usr/bin/{s}", .{tool}), .{})) |_|
            try alloc.print("/usr/bin/{s}", .{tool})
        else |_| if (cwd.access(io, try alloc.print("/usr/local/bin/{s}", .{tool}), .{})) |_|
            try alloc.print("/usr/local/bin/{s}", .{tool})
        else |_|
            continue;

        cwd.hardLink(target, bin_dir, tool, io, .{ .follow_symlinks = true }) catch {
            cwd.copyFile(target, bin_dir, tool, io, .{}) catch continue;
            try bin_dir.setFilePermissions(io, tool, .executable_file, .{});
        };
    }
}

pub fn read_config(gpa: std.mem.Allocator, io: std.Io) !Config {
    const cwd = std.Io.Dir.cwd();

    var file = cwd.openFile(io, paths.weft_config_file, .{}) catch |err| {
        if (err == error.AccessDenied)
            log(.config, .err, "cannot read {s}: permission denied (must be run as root)", .{paths.weft_config_file});
        return err;
    };
    defer file.close(io);

    const stat = try file.stat(io);

    if ((stat.permissions.toMode() & 0o777) != read_only_user_permissions.toMode()) {
        log(.config, .err, "{s} has insecure permissions, must be 0600", .{paths.weft_config_file});
        return error.InsecurePermissions;
    }
    var buff: [4 << 10]u8 = undefined;
    var reader = file.reader(io, &buff);
    const content: [:0]const u8 = try reader.interface.allocRemainingAlignedSentinel(
        gpa,
        .unlimited,
        .of(u8),
        0,
    );
    defer gpa.free(content);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return try zoton.deserialize_leaky(gpa, arena.allocator(), content, Config);
}

pub fn read_clients_leaky(ara: std.mem.Allocator, io: std.Io) !Clients {
    const content = std.Io.Dir.cwd().readFileAlloc(
        io,
        paths.weft_config_clients,
        ara,
        .unlimited,
    ) catch |err|
        return if (err == error.FileNotFound)
            .{}
        else
            err;

    var slice: []const u8 = content;
    const res = try zoto.deserialize_versioned_leaky(ara, &slice, client_versions, .{ .header = true });
    if (res.upgraded) {
        log(.load_keys, .info, "upgraded {s} to latest schema", .{paths.weft_config_clients});
        write_clients(io, res.value) catch |err|
            log(.load_keys, .warn, "could not persist upgraded {s}: {any}", .{ paths.weft_config_clients, err });
    }
    return res.value;
}

pub fn write_clients(io: std.Io, clients: Clients) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, paths.weft_config);

    var atomic = try cwd.createFileAtomic(io, paths.weft_config_clients, .{
        .replace = true,
        .permissions = domain.readable_file_permissions,
    });
    defer atomic.deinit(io);

    var buf: [256]u8 = undefined;
    var writer = atomic.file.writer(io, &buf);

    try zoto.serialize(&writer.interface, Clients, clients, .{ .header = true });
    try writer.interface.flush();
    try atomic.replace(io);
}

pub fn add_client(gpa: std.mem.Allocator, io: std.Io, client: Client) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const clients = try read_clients_leaky(alloc, io);
    for (clients.items) |existing| {
        if (std.mem.eql(u8, existing.name, client.name))
            return error.ClientAlreadyExists;
        if (std.mem.eql(u8, &existing.key.bytes, &client.key.bytes))
            return error.KeyAlreadyRegistered;
    }

    const updated = try alloc.alloc(Client, clients.items.len + 1);
    @memcpy(updated[0..clients.items.len], clients.items);
    updated[clients.items.len] = client;

    try write_clients(io, .{ .items = updated });
}

pub fn set_workspace_rule(
    gpa: std.mem.Allocator,
    io: std.Io,
    client_name: []const u8,
    pattern: []const u8,
    spec: []const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const clients = try read_clients_leaky(alloc, io);
    const updated = try alloc.dupe(Client, clients.items);

    const target = for (updated) |*c| {
        if (std.mem.eql(u8, c.name, client_name))
            break c;
    } else return error.ClientNotFound;

    const existing_idx: ?usize = for (target.workspaces, 0..) |r, i| {
        if (std.mem.eql(u8, r.pattern, pattern))
            break i;
    } else null;

    const base_perms = if (existing_idx) |i|
        target.workspaces[i].permissions
    else
        WorkspacePermissions.none;
    const new_perms = try base_perms.apply(spec);

    if (new_perms.is_none()) {
        if (existing_idx) |idx| {
            const new_rules = try alloc.alloc(WorkspaceRule, target.workspaces.len - 1);
            @memcpy(new_rules[0..idx], target.workspaces[0..idx]);
            @memcpy(new_rules[idx..], target.workspaces[idx + 1 ..]);
            target.workspaces = new_rules;
        }
    } else if (existing_idx) |idx| {
        const new_rules = try alloc.dupe(WorkspaceRule, target.workspaces);
        new_rules[idx].permissions = new_perms;
        target.workspaces = new_rules;
    } else {
        const new_rules = try alloc.alloc(WorkspaceRule, target.workspaces.len + 1);
        @memcpy(new_rules[0..target.workspaces.len], target.workspaces);
        new_rules[target.workspaces.len] = .{
            .pattern = pattern,
            .permissions = new_perms,
        };
        target.workspaces = new_rules;
    }

    try write_clients(io, .{ .items = updated });
}

pub fn set_client_opts(
    gpa: std.mem.Allocator,
    io: std.Io,
    client_name: []const u8,
    daemon_spec: ?[]const u8,
    expires: ?std.Io.Timestamp,
    clear_expires: bool,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const clients = try read_clients_leaky(alloc, io);
    const updated = try alloc.dupe(Client, clients.items);

    const target = for (updated) |*c| {
        if (std.mem.eql(u8, c.name, client_name))
            break c;
    } else return error.ClientNotFound;

    if (daemon_spec) |spec|
        target.daemon = try target.daemon.apply(spec);
    if (clear_expires)
        target.expires = null
    else if (expires) |exp|
        target.expires = exp;

    try write_clients(io, .{ .items = updated });
}

pub fn set_client_disabled(gpa: std.mem.Allocator, io: std.Io, client_name: []const u8, disabled: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const clients = try read_clients_leaky(alloc, io);
    const updated = try alloc.dupe(Client, clients.items);

    const target = for (updated) |*c| {
        if (std.mem.eql(u8, c.name, client_name))
            break c;
    } else return error.ClientNotFound;

    target.disabled = disabled;
    try write_clients(io, .{ .items = updated });
}

pub fn remove_client(gpa: std.mem.Allocator, io: std.Io, client_name: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const clients = try read_clients_leaky(alloc, io);
    const idx = for (clients.items, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, client_name))
            break i;
    } else return error.ClientNotFound;

    const updated = try alloc.alloc(Client, clients.items.len - 1);
    @memcpy(updated[0..idx], clients.items[0..idx]);
    @memcpy(updated[idx..], clients.items[idx + 1 ..]);

    try write_clients(io, .{ .items = updated });
}
