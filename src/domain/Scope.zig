const std = @import("std");

const zoton = @import("zoton");

pub const Ref = struct {
    raw: []const u8,
    dot: usize,

    pub fn parse(raw: []const u8) !@This() {
        const d = std.mem.indexOfScalar(u8, raw, '.') orelse return error.InvalidRef;
        if (d == raw.len - 1 or std.mem.indexOfScalarPos(u8, raw, d + 1, '.') != null)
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
};

pub const Mount = struct {
    []const u8,
    enum { tmpfs, read, read_write, shared },
    []const u8,
};

pub const Links = struct {
    vars: zoton.Map([]const u8) = .empty,
    vars_from: []const []const u8 = &.{},
    pkgs: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
    mounts: []const []const u8 = &.{},

    pub const empty: @This() = .{};
};

pub const Namespace = struct {
    vars: zoton.Map([]const u8) = .empty,
    pkgs: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
    artifacts: zoton.Map([]const u8) = .empty,
    mounts: []const Mount = &.{},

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

pub fn evalExprLeaky(
    self: @This(),
    ara: std.mem.Allocator,
    expr: []const u8,
) ![]const u8 {
    if (std.mem.indexOfScalar(u8, expr, '{') == null) {
        const ref: Ref = try .parse(expr);
        const ns_name = ref.ns() orelse return error.InvalidRef;
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        return ns.vars.get(ref.key()) orelse error.MissingScopeVar;
    }

    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, expr, pos, '{')) |open| {
        try out.appendSlice(ara, expr[pos..open]);
        const close = std.mem.indexOfScalarPos(u8, expr, open + 1, '}') orelse return error.InvalidFormat;
        const ref: Ref = try .parse(expr[open + 1 .. close]);
        const ns_name = ref.ns() orelse return error.InvalidRef;
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        const val = ns.vars.get(ref.key()) orelse return error.MissingScopeVar;
        try out.appendSlice(ara, val);
        pos = close + 1;
    }
    try out.appendSlice(ara, expr[pos..]);
    return try out.toOwnedSlice(ara);
}

pub fn applyLinksLeaky(
    self: @This(),
    ara: std.mem.Allocator,
    base: Namespace,
    links: Links,
) !Namespace {
    var vars: zoton.Map([]const u8) = try base.vars.clone(ara);
    for (links.vars_from) |ns_name| {
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        for (ns.vars.items) |entry|
            if (vars.get(entry.@"0") == null)
                try vars.set(ara, entry.@"0", entry.@"1");
    }
    for (links.vars.items) |entry|
        try vars.set(ara, entry.@"0", try self.evalExprLeaky(ara, entry.@"1"));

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

    var paths: std.ArrayList([]const u8) = try .initCapacity(ara, base.paths.len);
    for (base.paths) |p|
        paths.appendAssumeCapacity(p);
    for (links.paths) |ns_name| {
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        for (ns.paths) |p|
            for (paths.items) |existing| {
                if (std.mem.eql(u8, existing, p))
                    break;
            } else try paths.append(ara, p);
    }

    var mounts: std.ArrayList(Mount) = try .initCapacity(ara, base.mounts.len);
    for (base.mounts) |m|
        mounts.appendAssumeCapacity(m);
    for (links.mounts) |ns_name| {
        const ns = self.namespaces.get(ns_name) orelse return error.NamespaceNotFound;
        for (ns.mounts) |m|
            for (mounts.items) |existing| {
                if (std.mem.eql(u8, existing.@"0", m.@"0"))
                    break;
            } else try mounts.append(ara, m);
    }

    return .{
        .vars = vars,
        .pkgs = try pkgs.toOwnedSlice(ara),
        .paths = try paths.toOwnedSlice(ara),
        .artifacts = try base.artifacts.clone(ara),
        .mounts = try mounts.toOwnedSlice(ara),
    };
}
