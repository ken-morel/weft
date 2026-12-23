const std = @import("std");
const zoton = @import("zoton");

pub const Ref = struct {
    raw: []const u8,
    dot: usize,

    pub const Zoto = []const u8;

    pub fn zotoFrom(_: ?std.mem.Allocator, self: @This()) !Zoto {
        return self.raw;
    }

    pub fn zotoTo(_: ?std.mem.Allocator, raw: Zoto) !@This() {
        const d = std.mem.indexOfScalar(u8, raw, '.') orelse return error.InvalidRef;
        if (d == raw.len - 1)
            return error.InvalidRef;
        if (std.mem.indexOfScalarPos(u8, raw, d + 1, '.') != null)
            return error.InvalidRef;
        return .{
            .raw = raw,
            .dot = d,
        };
    }

    pub fn ns(self: @This()) ?[]const u8 {
        return if (self.dot == 0)
            null
        else
            self.raw[0..self.dot];
    }

    pub fn key(self: @This()) []const u8 {
        return self.raw[self.dot + 1 ..];
    }

    pub fn dupe(self: @This(), gpa: std.mem.Allocator) !@This() {
        return .{
            .raw = try gpa.dupe(u8, self.raw),
            .dot = self.dot,
        };
    }
};

pub const Links = struct {
    vars: zoton.Map(Ref) = .empty,
    pkgs: []const []const u8 = &.{},

    pub const empty: @This() = .{};
};

pub const Namespace = struct {
    vars: zoton.Map([]const u8) = .empty,
    pkgs: []const []const u8 = &.{},
    artifacts: zoton.Map([]const u8) = .empty,

    pub const empty: @This() = .{};
};

namespaces: std.StringHashMapUnmanaged(Namespace) = .empty,

pub const empty: @This() = .{};

pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
    self.namespaces.deinit(gpa);
    self.* = undefined;
}

pub fn put(self: *@This(), gpa: std.mem.Allocator, name: []const u8, ns: Namespace) !void {
    return try self.namespaces.put(gpa, name, ns);
}

pub fn get(self: @This(), name: []const u8) ?Namespace {
    return self.namespaces.get(name);
}

pub fn applyLinksLeaky(
    self: @This(),
    ara: std.mem.Allocator,
    base: Namespace,
    links: Links,
) !Namespace {
    var vars: zoton.Map([]const u8) = try base.vars.clone(ara);
    for (links.vars.items) |entry| {
        const ref = entry.@"1";
        const ns_name = ref.ns() orelse return error.InvalidRef;
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        const val = ns.vars.get(ref.key()) orelse return error.MissingScopeVar;
        try vars.set(ara, entry.@"0", val);
    }

    var pkgs: std.ArrayList([]const u8) = try .initCapacity(ara, base.pkgs.len);
    for (base.pkgs) |pkg|
        pkgs.appendAssumeCapacity(pkg);
    for (links.pkgs) |ns_name| {
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        for (ns.pkgs) |pkg|
            for (pkgs.items) |existing| {
                if (std.mem.eql(u8, existing, pkg))
                    break;
            } else try pkgs.append(ara, pkg);
    }

    return .{
        .vars = vars,
        .pkgs = try pkgs.toOwnedSlice(ara),
        .artifacts = try base.artifacts.clone(ara),
    };
}
