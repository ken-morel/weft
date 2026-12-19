const std = @import("std");
const zoto = @import("zoto");
const RwLock = @import("domain.zig").RwLock;
const Task = @import("Task.zig");

pub const Artifact = struct {
    id: Task.Id,
};

pub const Namespace = struct {
    envars: std.StringHashMapUnmanaged([]const u8),
    packages: std.StringHashMapUnmanaged([]const u8),
    artifacts: std.StringHashMapUnmanaged(Artifact),
};

pub const Scope = struct {
    gpa: std.mem.Allocator,

    namespaces: std.StringHashMapUnmanaged(Namespace),

    pub fn init(gpa: std.mem.Allocator) @This() {
        return .{
            .gpa = gpa,
            .env = .empty,
        };
    }
    pub fn deinit(self: *@This()) void {
        self.namespaces.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn namespace(self: *@This(), name: []const u8, comptime create: bool) if (create) *Namespace else ?*Namespace {
        if (comptime !create)
            return self.namespaces.get(name);
        const owned_name = try self.gpa.dupe(u8, name);
        const names = namespace: {
            errdefer self.gpa.free(owned_name);
            break :namespace try self.env.getOrPutValue(self.gpa, owned_name, .init(self.gpa));
        };
        if (names.found_existing)
            self.gpa.free(owned_name);
        return names.value_ptr.*;
    }
};
