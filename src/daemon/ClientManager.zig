const std = @import("std");
const domain = @import("../domain/domain.zig");
const paths = @import("../domain/paths.zig");
const Workspace = @import("../domain/Workspace.zig");
const Crypt = @import("../wire/Crypt.zig");
const clinternal = @import("clinternal.zig");
const Daemon = @import("Daemon.zig");
const race = @import("race");

clients_arena: std.heap.ArenaAllocator,
clients: []const Client,
plugin_arena: std.heap.ArenaAllocator,
plugin_clients: std.ArrayList(Client),
mutex: std.Io.RwLock,

pub const ClientId = union(enum) {
    name: []const u8,
    key: []const u8,
};

pub fn init(gpa: std.mem.Allocator) @This() {
    return .{
        .clients_arena = .init(gpa),
        .clients = &.{},
        .plugin_arena = .init(gpa),
        .plugin_clients = .empty,
        .mutex = .init,
    };
}

pub fn deinit(self: *@This(), io: std.Io) void {
    self.mutex.lockUncancelable(io);
    self.clients_arena.deinit();
    self.plugin_arena.deinit();
    self.* = undefined;
}

pub fn reload(self: *@This(), io: std.Io, gpa: std.mem.Allocator) !void {
    const log = std.log.scoped(.client_manager);
    const dir = try std.Io.Dir.cwd().createDirPathOpen(
        io,
        paths.weft_config_clients,
        .{ .open_options = .{ .iterate = true } },
    );
    defer dir.close(io);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const ara = arena.allocator();

    var clients_dir_iter = dir.iterate();
    var clients: std.ArrayList(Client) = .empty;
    defer clients.deinit(ara);
    while (try clients_dir_iter.next(io)) |entry| {
        if (entry.kind != .directory) {
            log.warn("Ignoring non-directory entry '{s}' in clients directory", .{entry.name});
            continue;
        }
        const client_dir = try dir.openDir(io, entry.name, .{ .iterate = true });
        defer client_dir.close(io);
        const client: Client = try .loadLeaky(ara, io, client_dir, entry.name);
        try clients.append(ara, client);
    }
    {
        log.info("Acquiring lock on clients", .{});
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        self.clients = try clients.toOwnedSlice(ara);
        self.clients_arena.deinit();

        self.clients_arena = arena;
    }
    log.info("Reloaded {d} clients", .{self.clients.len});
}

pub const Client = struct {
    name: []const u8,
    key: Crypt.Key,
    daemon: Daemon.Permissions,
    workspaces: std.StringHashMapUnmanaged(Workspace.Permissions),

    pub fn loadLeaky(ara: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, client_name: []const u8) !@This() {
        const log = std.log.scoped(.client_manager_load_client);
        const name = try ara.dupe(u8, client_name);
        var key_buf: [128]u8 = undefined;
        const key_raw = try dir.readFile(io, "key", &key_buf);
        const key, _ = try parseKeyHex(key_raw);

        const daemon: Daemon.Permissions = daemon: {
            const daemon_dir = dir.openDir(
                io,
                "daemon",
                .{ .iterate = true },
            ) catch |err|
                if (err == error.FileNotFound)
                    break :daemon .none
                else
                    return err;
            defer daemon_dir.close(io);
            break :daemon Daemon.Permissions.readDir(
                io,
                daemon_dir,
            ) catch |err| {
                log.err(
                    "Error loading client config for {s}/daemon: {any} (valid permissions: {s})",
                    .{ name, err, comptime formatFieldNames(Daemon.Permissions.field_names) },
                );
                return err;
            };
        };

        var workspaces: std.StringHashMapUnmanaged(Workspace.Permissions) = .empty;
        errdefer workspaces.deinit(ara);
        var iter = dir.iterate();
        while (try iter.next(io)) |entry|
            if (entry.kind == .directory and !std.mem.eql(u8, entry.name, "daemon")) {
                Workspace.validatePattern(
                    entry.name,
                ) catch |err| {
                    log.err("Invalid workspace pattern '{s}' for client '{s}': {any}", .{ entry.name, name, err });
                    return err;
                };
                const perm_dir = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer perm_dir.close(io);

                const perms: Workspace.Permissions = Workspace.Permissions.readDir(
                    io,
                    perm_dir,
                ) catch |err| {
                    log.err(
                        "Error loading client config for {s}/{s}: {any} (valid permissions: {s})",
                        .{ name, entry.name, err, comptime formatFieldNames(Workspace.Permissions.field_names) },
                    );
                    return err;
                };
                try workspaces.put(ara, try ara.dupe(u8, entry.name), perms);
            };

        return .{
            .name = name,
            .key = key,
            .daemon = daemon,
            .workspaces = workspaces,
        };
    }

    pub fn workspace(self: @This(), name: []const u8) Workspace.Permissions {
        const is_sys = Workspace.isSystemWorkspaceName(name);
        return if (is_sys and self.daemon.has(.workspace_system))
            .all
        else if (!is_sys and self.daemon.has(.workspace))
            .all
        else perms: {
            var acc: Workspace.Permissions = .none;
            var iter = self.workspaces.iterator();
            while (iter.next()) |entry|
                if (Workspace.patternMatches(name, entry.key_ptr.*)) {
                    acc.flags = @fromBackingInt(@backingInt(acc.flags) | @backingInt(entry.value_ptr.flags));
                };
            break :perms acc;
        };
    }
};

pub fn lock(self: *@This(), io: std.Io, method: union(enum) { key: Crypt.Key, name: []const u8 }, block: bool) !?*const Client {
    if (block)
        try self.mutex.lockShared(io)
    else if (!self.mutex.tryLockShared(io))
        return null;

    return switch (method) {
        .key => |key| for (self.clients) |*client| {
            if (std.crypto.timing_safe.eql(Crypt.Key, client.key, key))
                break client;
        } else for (self.plugin_clients.items) |*client| {
            if (std.crypto.timing_safe.eql(Crypt.Key, client.key, key))
                break client;
        } else {
            self.mutex.unlockShared(io);
            return null;
        },
        .name => |name| for (self.clients) |*client| {
            if (std.mem.eql(u8, client.name, name))
                break client;
        } else for (self.plugin_clients.items) |*client| {
            if (std.mem.eql(u8, client.name, name))
                break client;
        } else {
            self.mutex.unlockShared(io);
            return null;
        },
    };
}

pub fn registerPlugin(self: *@This(), io: std.Io, gpa: std.mem.Allocator, plugin_name: []const u8) !Crypt.Key {
    const log = std.log.scoped(.client_manager_plugin);
    var key: Crypt.Key = undefined;
    io.random(&key);

    try self.mutex.lock(io);
    defer self.mutex.unlock(io);

    const ara = self.plugin_arena.allocator();
    const client_name = try ara.print("@plugin.{s}", .{plugin_name});

    var daemon_perms: Daemon.Permissions = .none;
    var workspaces: std.StringHashMapUnmanaged(Workspace.Permissions) = .empty;
    try workspaces.put(ara, client_name, .all);

    const client_dir_path = try gpa.print(paths.weft_config_client, .{client_name});
    defer gpa.free(client_dir_path);

    if (std.Io.Dir.cwd().openDir(io, client_dir_path, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        daemon_perms = if (dir.openDir(io, "daemon", .{ .iterate = true })) |daemon_dir| blk: {
            defer daemon_dir.close(io);
            break :blk try Daemon.Permissions.readDir(io, daemon_dir);
        } else |err|
            if (err == error.FileNotFound)
                .none
            else
                return err;

        var iter = dir.iterate();
        while (try iter.next(io)) |entry|
            if (entry.kind == .directory and !std.mem.eql(u8, entry.name, "daemon")) {
                try Workspace.validatePattern(entry.name);
                const perm_dir = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer perm_dir.close(io);
                const perms: Workspace.Permissions = try .readDir(io, perm_dir);
                try workspaces.put(ara, try ara.dupe(u8, entry.name), perms);
            };
        log.info("loaded permission overrides for plugin client {s}", .{client_name});
    } else |err|
        if (err != error.FileNotFound)
            return err;

    try self.plugin_clients.append(ara, .{
        .name = client_name,
        .key = key,
        .daemon = daemon_perms,
        .workspaces = workspaces,
    });
    return key;
}

pub fn unregisterPlugin(self: *@This(), io: std.Io, key: Crypt.Key) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    for (self.plugin_clients.items, 0..) |client, i|
        if (std.crypto.timing_safe.eql(Crypt.Key, client.key, key)) {
            _ = self.plugin_clients.swapRemove(i);
            return;
        };
}

pub fn release(self: *@This(), io: std.Io) void {
    self.mutex.unlockShared(io);
}

fn formatFieldNames(comptime names: []const []const u8) []const u8 {
    var out: []const u8 = "";
    for (names, 0..) |n, i| {
        if (i > 0)
            out = out ++ ", ";
        out = out ++ n;
    }
    return out;
}

fn parseKeyHex(raw: []const u8) !struct { Crypt.Key, [64]u8 } {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len != 64)
        return error.InvalidKey;
    var bytes: Crypt.Key = undefined;
    _ = std.fmt.hexToBytes(&bytes, trimmed) catch return error.InvalidKey;
    return .{ bytes, std.fmt.bytesToHex(bytes, .lower) };
}

fn parseWorkspaceSpec(raw: []const u8) !struct { []const u8, []const u8 } {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return error.InvalidWorkspaceSpec;
    const pattern = raw[0..eq];
    const spec = raw[eq + 1 ..];
    try Workspace.validatePattern(pattern);
    if (std.mem.eql(u8, pattern, "daemon") or std.mem.eql(u8, pattern, "key"))
        return error.ReservedWorkspacePattern;
    return .{ pattern, spec };
}

fn findClientByKey(
    gpa: std.mem.Allocator,
    io: std.Io,
    clients_dir: std.Io.Dir,
    key: Crypt.Key,
    skip_name: ?[]const u8,
) !?[]u8 {
    var iter = clients_dir.iterate();
    return while (try iter.next(io)) |entry| {
        if (entry.kind != .directory)
            continue;
        if (skip_name) |skip|
            if (std.mem.eql(u8, entry.name, skip))
                continue;
        const cdir = clients_dir.openDir(io, entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer cdir.close(io);
        var key_buf: [128]u8 = undefined;
        const key_raw = cdir.readFile(io, "key", &key_buf) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        const parsed_key, _ = parseKeyHex(key_raw) catch continue;
        if (std.crypto.timing_safe.eql(Crypt.Key, parsed_key, key))
            break try gpa.dupe(u8, entry.name);
    } else null;
}

fn resolveClientName(
    gpa: std.mem.Allocator,
    io: std.Io,
    clients_dir: std.Io.Dir,
    id: ClientId,
) ![]u8 {
    return switch (id) {
        .name => |n| {
            if (!domain.isValidName(n, false))
                return error.InvalidClientName;
            clients_dir.access(
                io,
                n,
                .{},
            ) catch |err| return switch (err) {
                error.FileNotFound => error.ClientNotFound,
                else => err,
            };
            return try gpa.dupe(u8, n);
        },
        .key => |k| {
            const parsed_key, _ = try parseKeyHex(k);
            return (try findClientByKey(gpa, io, clients_dir, parsed_key, null)) orelse
                error.ClientNotFound;
        },
    };
}

pub fn add(
    gpa: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    key_hex: []const u8,
    daemon_spec: []const u8,
    workspace_specs: []const []const u8,
) !void {
    const log = std.log.scoped(.client_manager);
    if (!domain.isValidName(name, false)) {
        log.err("Invalid client name '{s}'", .{name});
        return error.InvalidClientName;
    }
    const key_bytes, const key_lower = parseKeyHex(
        key_hex,
    ) catch {
        log.err("Invalid client public key (expected 64 hex chars)", .{});
        return error.InvalidKey;
    };
    const daemon_perms = Daemon.Permissions.none.apply(
        daemon_spec,
    ) catch |err| {
        log.err("Invalid daemon permission spec '{s}' (valid: {s}, templates: none, all, monitor, sudo)", .{
            daemon_spec,
            comptime formatFieldNames(Daemon.Permissions.field_names),
        });
        return err;
    };

    var parsed_ws: std.ArrayList(struct { []const u8, Workspace.Permissions }) = try .initCapacity(gpa, workspace_specs.len);
    defer parsed_ws.deinit(gpa);

    for (workspace_specs) |raw| {
        const pattern, const spec = parseWorkspaceSpec(
            raw,
        ) catch |err| {
            log.err("Invalid workspace spec '{s}' (expected <pattern>=<perms>): {any}", .{ raw, err });
            return err;
        };
        const perms = if (spec.len == 0)
            Workspace.Permissions.none
        else
            Workspace.Permissions.none.apply(
                spec,
            ) catch |err| {
                log.err("Invalid workspace permission spec '{s}' (valid: {s}, templates: none, all, read, deploy, monitor, sudo)", .{
                    spec,
                    comptime formatFieldNames(Workspace.Permissions.field_names),
                });
                return err;
            };
        parsed_ws.appendAssumeCapacity(.{ pattern, perms });
    }

    const clients_dir = try std.Io.Dir.cwd().createDirPathOpen(
        io,
        paths.weft_config_clients,
        .{ .open_options = .{ .iterate = true } },
    );
    defer clients_dir.close(io);

    if (clients_dir.access(io, name, .{})) |_| {
        log.err("Client '{s}' already exists", .{name});
        return error.ClientAlreadyExists;
    } else |err| if (err != error.FileNotFound)
        return err;

    if (try findClientByKey(gpa, io, clients_dir, key_bytes, null)) |existing| {
        defer gpa.free(existing);
        log.err("Key is already registered to client '{s}'", .{existing});
        return error.DuplicateClientKey;
    }

    const client_dir = try clients_dir.createDirPathOpen(
        io,
        name,
        .{ .open_options = .{ .iterate = true } },
    );
    defer client_dir.close(io);
    errdefer clients_dir.deleteTree(io, name) catch {};

    try race.writeFileAtomic(io, client_dir, "key", &key_lower, .{
        .replace = true,
        .permissions = domain.readable_file_permissions,
    });

    if (!daemon_perms.eql(.none)) {
        const daemon_dir = try client_dir.createDirPathOpen(
            io,
            "daemon",
            .{ .open_options = .{ .iterate = true } },
        );
        defer daemon_dir.close(io);
        try daemon_perms.writeDir(io, daemon_dir);
    }

    for (parsed_ws.items) |ws| {
        const pattern, const perms = ws;
        if (perms.eql(.none)) {
            client_dir.deleteTree(io, pattern) catch |err|
                if (err != error.FileNotFound)
                    return err;
        } else {
            const ws_dir = try client_dir.createDirPathOpen(
                io,
                pattern,
                .{ .open_options = .{ .iterate = true } },
            );
            defer ws_dir.close(io);
            try perms.writeDir(io, ws_dir);
        }
    }

    log.info("Added client '{s}' (daemon: {f})", .{ name, daemon_perms });
    clinternal.reload(io);
}

pub fn update(
    gpa: std.mem.Allocator,
    io: std.Io,
    id: ClientId,
    new_name: ?[]const u8,
    new_key: ?[]const u8,
    daemon_spec: ?[]const u8,
    workspace_specs: []const []const u8,
) !void {
    const log = std.log.scoped(.client_manager);
    const clients_dir = try std.Io.Dir.cwd().createDirPathOpen(
        io,
        paths.weft_config_clients,
        .{ .open_options = .{ .iterate = true } },
    );
    defer clients_dir.close(io);

    const old_name = resolveClientName(
        gpa,
        io,
        clients_dir,
        id,
    ) catch |err| {
        log.err("Client not found: {any}", .{err});
        return err;
    };
    defer gpa.free(old_name);

    if (new_name) |nn| {
        if (!domain.isValidName(nn, false)) {
            log.err("Invalid client name '{s}'", .{nn});
            return error.InvalidClientName;
        }
        if (!std.mem.eql(u8, nn, old_name))
            if (clients_dir.access(io, nn, .{})) |_| {
                log.err("Client '{s}' already exists", .{nn});
                return error.ClientAlreadyExists;
            } else |err| if (err != error.FileNotFound)
                return err;
    }

    const parsed_new_key: ?[64]u8 = if (new_key) |nk| parsed_new_key: {
        const key_bytes, const key_lower = parseKeyHex(
            nk,
        ) catch {
            log.err("Invalid client public key (expected 64 hex chars)", .{});
            return error.InvalidKey;
        };
        if (try findClientByKey(gpa, io, clients_dir, key_bytes, old_name)) |existing| {
            defer gpa.free(existing);
            log.err("Key is already registered to client '{s}'", .{existing});
            return error.DuplicateClientKey;
        }
        break :parsed_new_key key_lower;
    } else null;

    const client_dir = try clients_dir.openDir(io, old_name, .{ .iterate = true });
    var client_dir_closed = false;
    defer if (!client_dir_closed)
        client_dir.close(io);

    const next_daemon_perms: ?Daemon.Permissions = if (daemon_spec) |ds| next_daemon_perms: {
        const current: Daemon.Permissions = current: {
            const ddir = client_dir.openDir(
                io,
                "daemon",
                .{ .iterate = true },
            ) catch |err|
                if (err == error.FileNotFound)
                    break :current .none
                else
                    return err;
            defer ddir.close(io);
            break :current try Daemon.Permissions.readDir(io, ddir);
        };
        break :next_daemon_perms current.apply(
            ds,
        ) catch |err| {
            log.err("Invalid daemon permission spec '{s}' (valid: {s}, templates: none, all, monitor, sudo)", .{
                ds,
                comptime formatFieldNames(Daemon.Permissions.field_names),
            });
            return err;
        };
    } else null;

    var ws_updates: std.ArrayList(struct { []const u8, ?Workspace.Permissions }) = try .initCapacity(gpa, workspace_specs.len);
    defer ws_updates.deinit(gpa);

    for (workspace_specs) |raw| {
        const pattern, const spec = parseWorkspaceSpec(
            raw,
        ) catch |err| {
            log.err("Invalid workspace spec '{s}' (expected <pattern>=<perms>): {any}", .{ raw, err });
            return err;
        };
        if (spec.len == 0) {
            ws_updates.appendAssumeCapacity(.{ pattern, null });
            continue;
        }
        const current: Workspace.Permissions = current: {
            const wdir = client_dir.openDir(
                io,
                pattern,
                .{ .iterate = true },
            ) catch |err|
                if (err == error.FileNotFound)
                    break :current .none
                else
                    return err;
            defer wdir.close(io);
            break :current try Workspace.Permissions.readDir(io, wdir);
        };
        const next = current.apply(
            spec,
        ) catch |err| {
            log.err("Invalid workspace permission spec '{s}' (valid: {s}, templates: none, all, read, deploy, monitor, sudo)", .{
                spec,
                comptime formatFieldNames(Workspace.Permissions.field_names),
            });
            return err;
        };
        ws_updates.appendAssumeCapacity(.{ pattern, next });
    }

    if (parsed_new_key) |key_lower|
        try race.writeFileAtomic(io, client_dir, "key", &key_lower, .{
            .replace = true,
            .permissions = domain.readable_file_permissions,
        });

    if (next_daemon_perms) |dp|
        if (dp.eql(.none)) {
            client_dir.deleteTree(io, "daemon") catch |err|
                if (err != error.FileNotFound)
                    return err;
        } else {
            const daemon_dir = try client_dir.createDirPathOpen(
                io,
                "daemon",
                .{ .open_options = .{ .iterate = true } },
            );
            defer daemon_dir.close(io);
            try dp.writeDir(io, daemon_dir);
        };

    for (ws_updates.items) |u| {
        const pattern, const maybe_perms = u;
        if (maybe_perms) |perms| {
            if (perms.eql(.none)) {
                client_dir.deleteTree(io, pattern) catch |err|
                    if (err != error.FileNotFound)
                        return err;
            } else {
                const ws_dir = try client_dir.createDirPathOpen(
                    io,
                    pattern,
                    .{ .open_options = .{ .iterate = true } },
                );
                defer ws_dir.close(io);
                try perms.writeDir(io, ws_dir);
            }
        } else client_dir.deleteTree(io, pattern) catch |err|
            if (err != error.FileNotFound)
                return err;
    }

    if (new_name) |nn|
        if (!std.mem.eql(u8, nn, old_name)) {
            client_dir.close(io);
            client_dir_closed = true;
            try clients_dir.rename(old_name, clients_dir, nn, io);
            log.info("Updated and renamed client '{s}' -> '{s}'", .{ old_name, nn });
            clinternal.reload(io);
            return;
        };

    log.info("Updated client '{s}'", .{old_name});
    clinternal.reload(io);
}

pub fn clientPath(gpa: std.mem.Allocator, io: std.Io, id: ClientId) ![]u8 {
    const clients_dir = std.Io.Dir.cwd().openDir(
        io,
        paths.weft_config_clients,
        .{ .iterate = true },
    ) catch |err| return switch (err) {
        error.FileNotFound => error.ClientNotFound,
        else => err,
    };
    defer clients_dir.close(io);
    const name = try resolveClientName(gpa, io, clients_dir, id);
    defer gpa.free(name);
    return try gpa.print("{s}{s}", .{ paths.weft_config_clients, name });
}
