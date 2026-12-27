const std = @import("std");

fn validateUnitName(unit: []const u8) !void {
    if (unit.len == 0 or unit[0] == '-')
        return error.InvalidUnitName;
    if (std.mem.indexOfAny(u8, unit, &.{ 0, '\r', '\n' }) != null)
        return error.InvalidUnitName;
}

fn validatePropertyValue(value: []const u8) !void {
    if (std.mem.indexOfAny(u8, value, &.{ 0, '\r', '\n' }) != null)
        return error.InvalidPropertyValue;
}

pub const StandardOutput = union(enum) {
    inherit,
    null,
    tty,
    journal,
    kmsg,
    journal_plus_console,
    kmsg_plus_console,
    console,
    socket,
    file: []const u8,
    append: []const u8,
    truncate: []const u8,
    fd: []const u8,

    fn formatProperty(self: @This(), alloc: std.mem.Allocator, pre: []const u8) ![]const u8 {
        const tag = @tagName(self);
        const name: []const u8, const val: ?[]const u8 = switch (self) {
            .inherit, .null, .tty, .journal, .kmsg, .console, .socket => .{ tag[0..], null },
            .journal_plus_console => .{ "journal+console"[0..], null },
            .kmsg_plus_console => .{ "kmsg+console"[0..], null },
            .file, .append, .truncate, .fd => |val| .{ tag, val },
        };

        if (val) |v| {
            try validatePropertyValue(v);
            return try std.mem.join(alloc, &.{}, &.{ "-p", pre, "=", name, ":", v });
        }
        return try std.mem.join(alloc, &.{}, &.{ "-p", pre, "=", name });
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    unit: []const u8,
    opts: struct {
        cmd: []const []const u8,
        raw: []const []const u8 = &.{},
        unit: struct {
            description: ?[]const u8 = null,
            type: enum { simple, exec, oneshot, forking, notify, notify_reload, dbus, idle } = .simple,
        } = .{},
        run: struct {
            user: ?[]const u8 = null,
            group: ?[]const u8 = null,
            dynamic_user: bool = false,
            pipe: bool = false,
            pty: bool = false,
            collect: bool = false,
            remain_after_exit: bool = false,
            cwd: ?[]const u8 = null,
            env: []const []const u8 = &.{},
            wait: bool = false,
            state_directories: []const []const u8 = &.{},
            stdout: ?StandardOutput = null,
            stderr: ?StandardOutput = null,
            hooks: struct {
                prestart: ?[]const u8 = null,
                poststart: ?[]const u8 = null,
                poststop: ?[]const u8 = null,
            } = .{},
        } = .{},
        fs: struct {
            protect_home: enum { no, yes, tmpfs, read_only } = .no,
            protect_system: enum { no, yes, full, strict } = .no,
            read: []const []const u8 = &.{},
            write: [][]const u8 = &.{},
            inaccessible: []const []const u8 = &.{},
            private_tmp: bool = false,
            tmpfs: []const []const u8 = &.{},
            root_image: ?[]const u8 = null,
            bind_paths: []const []const u8 = &.{},
            bind_paths_read: []const []const u8 = &.{},
        } = .{},
        permissions: struct {
            no_new_privileges: bool = false,
            protect_kernel_tunables: bool = false,
            protect_kernel_modules: bool = false,
            protect_control_groups: bool = false,
            private_network: bool = false,
            capability_bounding_set: ?[]const u8 = null,
            private_devices: bool = false,
            restrict_address_families: ?[]const []const u8 = null,
        } = .{},
        resources: struct {
            memory_max: ?u64 = null,
            memory_high: ?u64 = null,
            cpu_quota: ?u16 = null,
            tasks_max: ?u32 = null,
            io_weight: ?u32 = null,
            timeout: ?u32 = null,
        } = .{},
    },
) !std.process.Child {
    try validateUnitName(unit);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var cmd: std.ArrayList([]const u8) = .empty;
    defer cmd.deinit(alloc);

    try cmd.append(alloc, "systemd-run");

    unit: {
        try cmd.append(
            alloc,
            try alloc.print("--unit={s}", .{unit}),
        );

        if (opts.unit.description) |desc| {
            try validatePropertyValue(desc);
            try cmd.append(
                alloc,
                try alloc.print("--description={s}", .{desc}),
            );
        }

        try cmd.append(
            alloc,
            switch (opts.unit.type) {
                .notify_reload => "--service-type=notify-reload",
                .simple => "--service-type=simple",
                .exec => "--service-type=exec",
                .oneshot => "--service-type=oneshot",
                .forking => "--service-type=forking",
                .notify => "--service-type=notify",
                .dbus => "--service-type=dbus",
                .idle => "--service-type=idle",
            },
        );
        break :unit;
    }
    run: {
        if (opts.run.user) |user| {
            try validatePropertyValue(user);
            try cmd.append(alloc, try alloc.print("-pUser={s}", .{user}));
        }
        if (opts.run.group) |group| {
            try validatePropertyValue(group);
            try cmd.append(alloc, try alloc.print("-pGroup={s}", .{group}));
        }

        if (opts.run.wait)
            try cmd.append(alloc, "--wait");
        if (opts.run.pipe)
            try cmd.append(alloc, "--pipe");
        if (opts.run.dynamic_user)
            try cmd.append(alloc, "-pDynamicUser=yes");
        if (opts.run.pty)
            try cmd.append(alloc, "--pty");
        if (opts.run.collect)
            try cmd.append(alloc, "--collect");
        if (opts.run.remain_after_exit)
            try cmd.append(alloc, "--remain-after-exit");

        for (opts.run.state_directories) |state_dir| {
            try validatePropertyValue(state_dir);
            try cmd.append(alloc, try alloc.print("-pStateDirectory={s}", .{state_dir}));
        }

        if (opts.run.cwd) |cwd| {
            try validatePropertyValue(cwd);
            try cmd.append(alloc, try alloc.print("--working-directory={s}", .{cwd}));
        }

        for (opts.run.env) |env| {
            try cmd.append(alloc, "-E");
            try cmd.append(alloc, env);
        }
        if (opts.run.stdout) |stdout|
            try cmd.append(alloc, try stdout.formatProperty(alloc, "StandardOutput"));

        if (opts.run.stderr) |stderr|
            try cmd.append(alloc, try stderr.formatProperty(alloc, "StandardError"));

        if (opts.run.hooks.prestart) |hook| {
            try validatePropertyValue(hook);
            try cmd.append(alloc, try alloc.print("-pExecStartPre={s}", .{hook}));
        }
        if (opts.run.hooks.poststart) |hook| {
            try validatePropertyValue(hook);
            try cmd.append(alloc, try alloc.print("-pExecStartPost={s}", .{hook}));
        }
        if (opts.run.hooks.poststop) |hook| {
            try validatePropertyValue(hook);
            try cmd.append(alloc, try alloc.print("-pExecStopPost={s}", .{hook}));
        }

        break :run;
    }
    fs: {
        switch (opts.fs.protect_home) {
            .no => {},
            .yes => try cmd.append(alloc, "-pProtectHome=yes"),
            .tmpfs => try cmd.append(alloc, "-pProtectHome=tmpfs"),
            .read_only => try cmd.append(alloc, "-pProtectHome=read-only"),
        }

        switch (opts.fs.protect_system) {
            .no => {},
            .yes => try cmd.append(alloc, "-pProtectSystem=yes"),
            .full => try cmd.append(alloc, "-pProtectSystem=full"),
            .strict => try cmd.append(alloc, "-pProtectSystem=strict"),
        }

        for (opts.fs.read) |read_path| {
            try validatePropertyValue(read_path);
            try cmd.append(alloc, try alloc.print("-pReadOnlyPaths=-{s}", .{read_path}));
        }

        for (opts.fs.write) |write_path| {
            try validatePropertyValue(write_path);
            try cmd.append(alloc, try alloc.print("-pReadWritePaths={s}", .{write_path}));
        }

        for (opts.fs.inaccessible) |inaccessible_path| {
            try validatePropertyValue(inaccessible_path);
            try cmd.append(alloc, try alloc.print("-pInaccessiblePaths={s}", .{inaccessible_path}));
        }

        if (opts.fs.private_tmp)
            try cmd.append(alloc, "-pPrivateTmp=yes");

        for (opts.fs.tmpfs) |spec| {
            try validatePropertyValue(spec);
            try cmd.append(alloc, try alloc.print("-pTemporaryFileSystem={s}", .{spec}));
        }

        if (opts.fs.root_image) |img| {
            try validatePropertyValue(img);
            try cmd.append(alloc, try alloc.print("-pRootImage={s}", .{img}));
        }

        for (opts.fs.bind_paths) |spec| {
            try validatePropertyValue(spec);
            try cmd.append(alloc, try alloc.print("-pBindPaths={s}", .{spec}));
        }
        for (opts.fs.bind_paths_read) |spec| {
            try validatePropertyValue(spec);
            try cmd.append(alloc, try alloc.print("-pBindReadOnlyPaths={s}", .{spec}));
        }

        break :fs;
    }
    permissions: {
        if (opts.permissions.no_new_privileges)
            try cmd.append(alloc, "-pNoNewPrivileges=yes");
        if (opts.permissions.protect_kernel_tunables)
            try cmd.append(alloc, "-pProtectKernelTunables=yes");
        if (opts.permissions.protect_kernel_modules)
            try cmd.append(alloc, "-pProtectKernelModules=yes");
        if (opts.permissions.protect_control_groups)
            try cmd.append(alloc, "-pProtectControlGroups=yes");

        if (opts.permissions.capability_bounding_set) |cap| {
            try validatePropertyValue(cap);
            try cmd.append(alloc, try alloc.print("-pCapabilityBoundingSet={s}", .{cap}));
        }

        if (opts.permissions.private_devices)
            try cmd.append(alloc, "-pPrivateDevices=yes");
        if (opts.permissions.private_network)
            try cmd.append(alloc, "-pPrivateNetwork=yes");

        if (opts.permissions.restrict_address_families) |addr| {
            for (addr) |a|
                try validatePropertyValue(a);
            try cmd.append(
                alloc,
                try alloc.print(
                    "-pRestrictAddressFamilies={s}",
                    .{try std.mem.join(alloc, " ", addr)},
                ),
            );
        }

        break :permissions;
    }
    resources: {
        if (opts.resources.memory_max) |memax|
            try cmd.append(alloc, try alloc.print("-pMemoryMax={d}M", .{memax}));

        if (opts.resources.memory_high) |memhigh|
            try cmd.append(alloc, try alloc.print("-pMemoryHigh={d}M", .{memhigh}));

        if (opts.resources.cpu_quota) |quota|
            try cmd.append(alloc, try alloc.print("-pCPUQuota={d}%", .{quota}));

        if (opts.resources.tasks_max) |max_tasks|
            try cmd.append(alloc, try alloc.print("-pTasksMax={d}", .{max_tasks}));

        if (opts.resources.io_weight) |io_weight|
            try cmd.append(alloc, try alloc.print("-pIOWeight={d}", .{io_weight}));

        if (opts.resources.timeout) |timeout|
            try cmd.append(alloc, try alloc.print("-pTimeoutStartSec={d}", .{timeout}));

        break :resources;
    }

    for (opts.raw) |arg|
        try cmd.append(alloc, arg);

    command: {
        try cmd.append(alloc, "--");
        for (opts.cmd) |arg|
            try cmd.append(alloc, arg);
        break :command;
    }

    return try std.process.spawn(io, .{
        .argv = cmd.items,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
}

fn checkStatus(term: std.process.Child.Term) !void {
    if (term != .exited or term.exited != 0)
        return error.SystemctlFailed;
}

pub fn freeze(io: std.Io, unit: []const u8) !void {
    try validateUnitName(unit);
    var child = try std.process.spawn(
        io,
        .{
            .argv = &.{ "systemctl", "freeze", "--", unit },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        },
    );
    try checkStatus(try child.wait(io));
}

pub fn kill(io: std.Io, unit: []const u8) !void {
    try validateUnitName(unit);
    var child = try std.process.spawn(
        io,
        .{
            .argv = &.{ "systemctl", "--no-ask-password", "kill", "--", unit },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        },
    );
    try checkStatus(try child.wait(io));
}

pub fn stop(io: std.Io, unit: []const u8) !void {
    try validateUnitName(unit);
    var child = try std.process.spawn(
        io,
        .{
            .argv = &.{ "systemctl", "--no-ask-password", "stop", "--", unit },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        },
    );
    try checkStatus(try child.wait(io));
}

pub fn isActive(io: std.Io, unit: []const u8) !bool {
    try validateUnitName(unit);
    var child = try std.process.spawn(
        io,
        .{
            .argv = &.{ "systemctl", "is-active", "--quiet", "--", unit },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        },
    );
    const term = try child.wait(io);
    return term == .exited and term.exited == 0;
}
