const std = @import("std");

const ClientInstall = @import("../client/ClientInstall.zig");
const Deployment = @import("../client/Deployment.zig");
const domain = @import("../domain/domain.zig");
const read_only_user_permissions = domain.read_only_user_permissions;
const paths = @import("../domain/paths.zig");
const proto = @import("../domain/proto.zig");
const Compermit = @import("compermit").Compermit;
const Glob = @import("Glob");
const zoton = @import("zoton");
const Crypt = @import("../wire/Crypt.zig");
const Workspace = @import("../domain/Workspace.zig");
const ClientManager = @import("ClientManager.zig");

pub const weft_binary = "/usr/local/bin/weft";

pub const Isolate = bitpack struct(u8) {
    cgroups: bool,
    mount: bool,
    pid: bool,
    net: bool,
    bin: bool = false,
    __pad: u3 = 0,

    pub const templates = [_]struct { []const u8, @This() }{
        .{ "kvm", .{ .cgroups = true, .mount = true, .pid = true, .net = true, .bin = false } },
        .{ "lxc", .{ .cgroups = false, .mount = true, .pid = true, .net = true, .bin = false } },
        .{ "vz", .{ .cgroups = false, .mount = false, .pid = false, .net = false, .bin = false } },
    };
    pub fn template(name: []const u8) ?@This() {
        return inline for (templates) |t| {
            if (std.mem.eql(u8, t.@"0", name))
                break t.@"1";
        } else null;
    }
    pub const default = template("kvm") orelse unreachable;
};

pub const Scale = bitpack struct(u42) {
    max_workers: u8,
    max_clients: u16 = 8,
    queue_size: u8 = 4,
    max_nix_downloads: u8 = 4,
    compress: bool,
    decompress: bool,

    pub const templates = [_]struct { []const u8, @This() }{
        .{ "atomic", .{ .max_workers = 2, .max_clients = 2, .queue_size = 2, .max_nix_downloads = 1, .compress = false, .decompress = false } },
        .{ "tiny", .{ .max_workers = 4, .max_clients = 4, .queue_size = 4, .max_nix_downloads = 2, .compress = false, .decompress = true } },
        .{ "small", .{ .max_workers = 8, .max_clients = 8, .queue_size = 4, .max_nix_downloads = 4, .compress = false, .decompress = true } },
        .{ "large", .{ .max_workers = 32, .max_clients = 32, .queue_size = 8, .max_nix_downloads = 6, .compress = true, .decompress = true } },
    };
    pub fn template(name: []const u8) ?@This() {
        return inline for (templates) |t| {
            if (std.mem.eql(u8, t.@"0", name))
                break t.@"1";
        } else null;
    }
    pub const default = template("small") orelse unreachable;
};

pub const Retention = bitpack struct(u65) {
    artifacts: u32 = 2,
    archive: u32 = 10,
    keep_nar: bool = false,
};

pub const Config = bitpack struct(u165) {
    port: u16 = 9338,
    isolate: Isolate = .default,
    scale: Scale = .default,
    retention: Retention = .{},
    log_level: domain.log.Level = domain.log.default_level,
    uid_start: u32 = 60000,

    pub fn fromTemplate(spec: ?[]const u8) !@This() {
        const log = std.log.scoped(.config);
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
                log.err(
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
        else |e| switch (e) {
            error.FileNotFound => {},
            error.AccessDenied => return .systemd,
            else => return e,
        }

        if (cwd.access(io, "/run/runit/runsvdir", .{})) |_|
            return .runit
        else |e| switch (e) {
            error.FileNotFound => {},
            error.AccessDenied => return .runit,
            else => return e,
        }

        if (cwd.access(io, "/run/openrc", .{})) |_|
            return .openrc
        else |e| switch (e) {
            error.FileNotFound => {},
            error.AccessDenied => return .openrc,
            else => return e,
        }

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
                if (pid <= 1)
                    return;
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
                try domain.spawnDetach(io, .{
                    .argv = &.{ weft_binary, "daemon", "run" },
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
        const log = std.log.scoped(.init_system_manager);
        var child = try std.process.spawn(io, .{
            .argv = cmd,
        });
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) {
            log.err("Error spawning task: {any}", .{term});
            return error.CallFailed;
        }
        return term;
    }
    pub fn setupWeftSvc(self: @This(), io: std.Io) !void {
        const log = std.log.scoped(.init_system);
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
                log.info("Creating sv folder", .{});
                try cwd.createDirPath(io, "/etc/sv/weft");
                try cwd.writeFile(io, .{ .data =
                    \\#!/usr/bin/sh
                    \\exec 2>&1
                    \\/usr/local/bin/weft daemon run
                , .sub_path = "/etc/sv/weft/run", .flags = .{
                    .permissions = .executable_file,
                } });
                const already_supervised = if (cwd.access(io, "/etc/sv/weft/supervise/ok", .{})) |_|
                    true
                else |err|
                    if (err == error.FileNotFound)
                        false
                    else
                        return err;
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
                            \\output_log="{s}"
                            \\error_log="{s}"
                            \\
                            \\stop() {{
                            \\    ebegin "Stopping ${{name}}"
                            \\    start-stop-daemon --stop --pidfile "${{pidfile}}" --retry TERM/5/KILL/5
                            \\    eend $?
                            \\}}
                            \\
                        , .{ weft_binary, paths.weft_pid, paths.weft_log, paths.weft_log }),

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

pub fn install(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, template: ?[]const u8) !void {
    const log = std.log.scoped(.daemon_install);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    const pid1: InitSystem = try InitSystem.detect(io) orelse {
        log.err("No supported init system found", .{});
        return error.NoInitSystemFound;
    };

    const should_stop = if (pid1 == .systemd)
        if (cwd.access(io, "/etc/systemd/system/weft.service", .{})) |_|
            true
        else |err|
            if (err == error.FileNotFound)
                false
            else
                return err
    else
        true;

    if (should_stop)
        pid1.stop(io, "weft") catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.info("Could not stop existing service: {any}", .{err});
        };

    install_exe: {
        const exe_path = try std.process.executablePathAlloc(io, alloc);

        if (!std.mem.eql(u8, exe_path, weft_binary))
            try cwd.copyFile(exe_path, cwd, weft_binary, io, .{});

        break :install_exe;
    }

    log.debug("installed binary to {s}", .{weft_binary});

    write_config: {
        var config = try Config.fromTemplate(template);

        if (readConfig(alloc, io)) |c| {
            config.port = c.port;
        } else |err| if (err != error.FileNotFound)
            return err;

        try cwd.createDirPath(io, paths.weft_config);

        var config_file = try cwd.createFileAtomic(io, paths.weft_config_file, .{
            .permissions = read_only_user_permissions,
            .replace = true,
        });
        defer config_file.deinit(io);

        var write_buffer: [4 << 10]u8 = undefined;
        var config_writer = config_file.file.writer(io, &write_buffer);

        try zoton.serialize(null, &config_writer.interface, Config, config);
        try config_writer.interface.flush();

        try config_file.replace(io);
        log.info("wrote daemon config to {s} (isolate: cgroups={}, mount={}, pid={}, net={}, bin={}; scale: max_workers={d})", .{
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
    try paths.ensureDirs(io);
    log.info("configuring service with init system: {s}", .{@tagName(pid1)});
    try pid1.setupWeftSvc(io);
    try setupBin(gpa, io);

    log.info("Setting up root client", .{});

    const client_install = try ClientInstall.init(gpa, alloc, io, env);

    const pub_key = client_install.identity.publicKey();
    ClientManager.add(
        gpa,
        io,
        "root",
        &std.fmt.bytesToHex(pub_key, .upper),
        "sudo",
        &.{},
    ) catch |err|
        if (err != error.ClientAlreadyExists)
            return err;

    log.info("weft daemon successfully installed and started", .{});
}

const allowed_tools =
    "sh,bash,dash,cat,cp,mv,rm,mkdir,rmdir,touch,chmod,chown,chgrp,ln,ls,readlink,realpath," ++
    "basename,dirname,mktemp,stat,sync,pwd,df,du,head,tail,sort,uniq,wc,cut,tr,tee,paste,split," ++
    "fold,fmt,nl,comm,csplit,join,expand,unexpand,od,tac,rev,md5sum,sha1sum,sha224sum," ++
    "sha256sum,sha384sum,sha512sum,b2sum,base64,base32,cksum,echo,printf,test,[,true,false," ++
    "sleep,env,printenv,date,uname,which,id,whoami,groups,timeout,kill,yes,nohup,expr,seq,grep," ++
    "egrep,fgrep,sed,awk,gawk,find,xargs,tar,gzip,gunzip,zcat,bzip2,bunzip2,bzcat,xz,unxz," ++
    "xzcat,zstd,unzstd,zip,unzip,diff,diff3,patch,cmp,file,weft";

pub fn setupBin(gpa: std.mem.Allocator, io: std.Io) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    var bin_dir: std.Io.Dir = try cwd.openDir(io, paths.weft_bin, .{});
    defer bin_dir.close(io);

    var tools = std.mem.splitScalar(u8, allowed_tools, ',');
    while (tools.next()) |tool| {
        if (bin_dir.access(io, tool, .{ .follow_symlinks = false })) |_|
            continue
        else |err| if (err != error.FileNotFound)
            return err;

        const target = target: {
            const p1 = try alloc.print("/bin/{s}", .{tool});
            if (cwd.access(io, p1, .{})) |_|
                break :target p1
            else |err| if (err != error.FileNotFound)
                return err;

            const p2 = try alloc.print("/usr/bin/{s}", .{tool});
            if (cwd.access(io, p2, .{})) |_|
                break :target p2
            else |err| if (err != error.FileNotFound)
                return err;

            const p3 = try alloc.print("/usr/local/bin/{s}", .{tool});
            if (cwd.access(io, p3, .{})) |_|
                break :target p3
            else |err| if (err != error.FileNotFound)
                return err;

            continue;
        };

        cwd.hardLink(target, bin_dir, tool, io, .{ .follow_symlinks = true }) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            cwd.copyFile(target, bin_dir, tool, io, .{}) catch |cerr| {
                if (cerr == error.Canceled)
                    return error.Canceled;
                continue;
            };
            try bin_dir.setFilePermissions(io, tool, .executable_file, .{});
        };
    }
}

pub fn readConfig(gpa: std.mem.Allocator, io: std.Io) !Config {
    const log = std.log.scoped(.config);
    const cwd = std.Io.Dir.cwd();

    var file = cwd.openFile(io, paths.weft_config_file, .{}) catch |err| {
        if (err == error.AccessDenied)
            log.err("cannot read {s}: permission denied (must be run as root)", .{paths.weft_config_file});
        return err;
    };
    defer file.close(io);

    const stat = try file.stat(io);

    if ((stat.permissions.toMode() & 0o777) != read_only_user_permissions.toMode()) {
        log.err("{s} has insecure permissions, must be 0600", .{paths.weft_config_file});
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
    return try zoton.deserializeLeaky(gpa, arena.allocator(), content, Config);
}
