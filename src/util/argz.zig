const std = @import("std");

pub const ArgzParseError = error{
    ExpectedCommand,
    InvalidCommand,
    InvalidArgument,
    UnexpectedArgument,
    ExpectedArgument,
    InvalidFlag,
    InvalidToggleFlag,
    DuplicatePositional,
};

fn flag_matches(a: []const u8, b: []const u8) bool {
    return if (a.len != b.len)
        false
    else for (a, b) |ca, cb| {
        const norm_a = if (ca == '-')
            '_'
        else
            ca;
        const norm_b = if (cb == '-')
            '_'
        else
            cb;
        if (norm_a != norm_b)
            break false;
    } else true;
}

pub const Args = struct {
    const Arg = union(enum) {
        value: []const u8,
        key_value: struct { []const u8, []const u8 },
        toggle: struct { []const u8, bool },
    };
    items: []?Arg,
    pub fn tokenize(gpa: std.mem.Allocator, raw_args: []const []const u8) !@This() {
        var args: std.ArrayList(?Arg) = try .initCapacity(gpa, raw_args.len);
        defer args.deinit(gpa);
        var skip = false;
        var positional_only = false;
        for (raw_args, 0..) |raw, i| {
            if (skip) {
                skip = false;
                continue;
            }
            if (!positional_only and std.mem.eql(u8, raw, "--")) {
                positional_only = true;
                continue;
            }
            if (!positional_only and is_flag(raw)) {
                if (is_neg_flag(raw) or i + 1 >= raw_args.len or is_flag(raw_args[i + 1]))
                    try args.append(gpa, .{ .toggle = .{ flag_name(raw) orelse unreachable, !is_neg_flag(raw) } })
                else if (i + 1 <= raw_args.len) {
                    try args.append(gpa, .{
                        .key_value = .{ flag_name(raw_args[i]) orelse unreachable, raw_args[i + 1] },
                    });
                    skip = true;
                } else return ArgzParseError.ExpectedArgument;
            } else try args.append(gpa, .{ .value = raw });
        }
        return .{
            .items = try args.toOwnedSlice(gpa),
        };
    }
    pub fn take_positional(self: *@This()) ?[]const u8 {
        return for (self.items) |*arg| {
            if (arg.*) |val|
                switch (val) {
                    .value => |s| {
                        arg.* = null;
                        break s;
                    },
                    else => continue,
                };
        } else null;
    }
    pub fn take_flag(self: *@This(), key: []const u8) ?[]const u8 {
        return for (self.items) |*arg| {
            if (arg.*) |a|
                switch (a) {
                    .key_value => |kv| if (flag_matches(kv.@"0", key)) {
                        arg.* = null;
                        break kv.@"1";
                    },
                    .toggle => |kv| if (flag_matches(kv.@"0", key)) {
                        arg.* = null;
                        break if (kv.@"1")
                            "true"
                        else
                            "false";
                    },
                    else => continue,
                };
        } else null;
    }
    pub inline fn take(self: *@This(), key: []const u8) ?[]const u8 {
        return self.take_flag(key) orelse self.take_positional();
    }

    pub fn deinit(self: @This(), alloc: std.mem.Allocator) void {
        alloc.free(self.items);
    }
    fn is_flag(str: []const u8) bool {
        if (str.len == 0 or str[0] != '-')
            return false;
        const name = std.mem.trimStart(u8, str, "-");
        return name.len > 0 and std.ascii.isAlphabetic(name[0]);
    }
    fn is_neg_flag(str: []const u8) bool {
        return is_flag(str) and std.mem.startsWith(
            u8,
            std.mem.trimStart(u8, str, "-"),
            "no-",
        );
    }
    fn flag_name(str: []const u8) ?[]const u8 {
        const name = std.mem.trimStart(u8, str, "-");
        return if (is_neg_flag(str))
            name[3..]
        else if (is_flag(str))
            name
        else
            null;
    }
};

pub fn Help(comptime name: []const u8, comptime T: anytype) type {
    return struct {
        pub const hidden = true;
        pub const doc = "Show help";
        pub const doc_command = "Document a specific command";
        pub const root = T;

        command: []const []const u8 = &.{},

        pub inline fn help(self: @This()) []const u8 {
            return doc_path(
                name,
                root,
                self.command,
            );
        }
        pub inline fn handle(self: @This()) void {
            std.debug.print("{s}", .{self.help()});
        }
        pub inline fn init(cmds: []const []const u8) @This() {
            return .{
                .command = cmds,
            };
        }
    };
}

pub inline fn parse(comptime A: type, alloc: std.mem.Allocator, io: ?std.Io, args: []const []const u8) anyerror!A {
    if (@typeInfo(A) == .@"union" and @hasField(A, "argz_help")) {
        const help_cmd = if (args.len > 0 and std.mem.eql(u8, args[0], "help"))
            args[1..]
        else for (args, 0..) |raw, i| {
            if (std.mem.eql(u8, raw, "--"))
                break null
            else if (std.mem.eql(u8, raw, "--help") or std.mem.eql(u8, raw, "-h"))
                break args[0..i];
        } else null;
        if (help_cmd) |cmd_slice|
            return @unionInit(
                A,
                "argz_help",
                @FieldType(A, "argz_help").init(cmd_slice),
            );
    }
    return switch (@typeInfo(A)) {
        inline .@"union" => try subcmd(A, alloc, io, args),
        else => try cmdargs(A, alloc, io, args),
    };
}

fn subcmd(comptime C: type, alloc: std.mem.Allocator, io: ?std.Io, args: []const []const u8) anyerror!C {
    if (args.len < 1)
        return ArgzParseError.ExpectedCommand;
    const a = @typeInfo(C);

    return switch (a) {
        inline .@"union" => |U| inline for (U.field_names, U.field_types) |field_name, field_type| {
            if (flag_matches(field_name, args[0]))
                break @unionInit(
                    C,
                    field_name,
                    try parse(field_type, alloc, io, args[1..]),
                );
        } else if (@hasField(C, "else"))
            @unionInit(
                C,
                "else",
                try parse(@FieldType(C, "else"), alloc, io, args),
            )
        else
            return error.InvalidCommand,
        inline else => @compileError("unreachable"),
    };
}

fn cmdargs(comptime A: type, ara: std.mem.Allocator, io: ?std.Io, raw_args: []const []const u8) !A {
    const S = switch (@typeInfo(A)) {
        inline .@"struct" => |S| S,
        inline .void => return {},
        inline else => @compileError("Only structs (and void) are accepted for commands. You may want to wrap " ++ @typeName(A) ++ " in a struct"),
    };

    var args: Args = try .tokenize(ara, raw_args);
    defer args.deinit(ara);

    var obj: A = undefined;
    fields: inline for (S.field_names, S.field_types, S.field_attrs) |field_name, field_type, field_attrs|
        @field(obj, field_name) = value: {
            switch (@typeInfo(field_type)) {
                inline .array => |Ar| {
                    var arr: field_type = undefined;
                    if (Ar.len == 0)
                        continue :fields;
                    var idx: usize = 0;
                    while (args.take(field_name)) |val| {
                        arr[idx] = try parse_value(Ar.child, ara, io, val);
                        idx += 1;
                        if (idx >= Ar.len)
                            break :value arr;
                    } else return ArgzParseError.ExpectedArgument;
                },

                inline .pointer => |Ptr| switch (Ptr.size) {
                    .slice => {
                        if (Ptr.child == u8) {
                            break :value if (args.take(field_name)) |val|
                                val
                            else
                                field_attrs.defaultValue(field_type) orelse
                                    return ArgzParseError.ExpectedArgument;
                        }
                        var list: std.ArrayList(Ptr.child) = .empty;
                        defer list.deinit(ara);
                        while (args.take(field_name)) |val| {
                            try list.append(
                                ara,
                                try parse_value(Ptr.child, ara, io, val),
                            );
                        }
                        break :value try list.toOwnedSlice(ara);
                    },
                    else => @compileError("Argz only supports slice pointers"),
                },

                inline else => break :value if (args.take(field_name)) |val|
                    try parse_value(
                        field_type,
                        ara,
                        io,
                        val,
                    )
                else
                    field_attrs.defaultValue(field_type) orelse
                        return ArgzParseError.ExpectedArgument,
            }
        };
    return obj;
}

pub fn parse_value(comptime T: type, alloc: std.mem.Allocator, io: ?std.Io, val: []const u8) anyerror!T {
    const a = @typeInfo(T);

    if (T == []const u8)
        return val;

    switch (a) {
        inline .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "argz_parse")) {
            const func = @as(
                fn (std.mem.Allocator, ?std.Io, []const u8) anyerror!T,
                @field(T, "argz_parse"),
            );
            return try func(alloc, io, val);
        },
        else => {},
    }

    return a: switch (a) {
        inline .optional => |Opt| return try parse_value(Opt.child, alloc, io, val),
        inline .bool => if (std.mem.eql(u8, val, "true"))
            true
        else if (std.mem.eql(u8, val, "false"))
            false
        else
            ArgzParseError.InvalidArgument,
        inline .int => std.fmt.parseInt(T, val, 10) catch
            ArgzParseError.InvalidArgument,
        inline .float => std.fmt.parseFloat(T, val) catch
            ArgzParseError.InvalidArgument,
        inline .@"enum" => |E| inline for (E.field_names, E.field_values) |field_name, field_value| {
            if (flag_matches(field_name, val))
                break :a @fromBackingInt(@intCast(field_value));
        } else ArgzParseError.InvalidArgument,
        inline .@"union" => |U| inline for (U.field_names, U.field_types) |field_name, field_type| {
            if (std.mem.startsWith(u8, val, field_name ++ "="))
                break :a @unionInit(
                    T,
                    field_name,
                    try parse_value(field_type, alloc, io, val[field_name.len + 1 ..]),
                );
        } else ArgzParseError.InvalidArgument,
        else => @compileError("Unsupported type: " ++ @typeName(T)),
    };
}

pub fn is_hidden(comptime P: type, comptime name: []const u8, comptime T: type) bool {
    return if (@hasDecl(P, "hidden_" ++ name))
        @field(P, "hidden_" ++ name)
    else
        comptime switch (@typeInfo(T)) {
            .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "hidden"))
                @field(T, "hidden")
            else
                false,
            else => false,
        };
}

pub fn doc(comptime name: []const u8, comptime T: type) []const u8 {
    @setEvalBranchQuota(100_000);
    return comptime switch (@typeInfo(T)) {
        .@"union" => |U| blk: {
            var out: []const u8 = "";

            if (docs.docstring(T)) |description|
                out = out ++ description ++ "\n\n";

            out = out ++ "Usage:\n  " ++ name ++ " <command> [options]\n";

            if (@hasField(T, "else"))
                out = out ++ "\n" ++ docs.arguments(@FieldType(T, "else"));

            out = out ++ "\nCommands:\n";

            for (U.field_names, U.field_types) |field_name, field_type| {
                if (std.mem.eql(u8, field_name, "else"))
                    continue;
                if (is_hidden(T, field_name, field_type))
                    continue;

                const desc = docs.docstring_arg(T, field_name) orelse (docs.docstring(field_type) orelse "");
                out = out ++ "  " ++ docs.pad_right(field_name, 18);
                if (desc.len > 0)
                    out = out ++ desc;
                out = out ++ "\n";
            }

            break :blk out;
        },

        .@"struct" => blk: {
            if (@hasDecl(T, "argz_parse"))
                break :blk "";

            var out: []const u8 = "";

            if (docs.docstring(T)) |description|
                out = out ++ description ++ "\n\n";

            const args_doc = docs.arguments(T);
            if (name.len > 0) {
                if (args_doc.len > 0) {
                    out = out ++ "Usage:\n  " ++ name ++ " [options]\n\n";
                } else {
                    out = out ++ "Usage:\n  " ++ name ++ "\n";
                }
            }
            if (args_doc.len > 0)
                out = out ++ "Arguments:\n" ++ args_doc;

            break :blk out;
        },
        .void => "",
        else => @compileError(
            "cannot document " ++ @typeName(T) ++
                "; expected a union, struct, or void",
        ),
    };
}
const docs = struct {
    fn pad_right(comptime str: []const u8, comptime width: usize) []const u8 {
        if (str.len >= width) return str ++ "  ";
        comptime var spaces: [width]u8 = undefined;
        @memset(&spaces, ' ');
        return str ++ spaces[0 .. width - str.len];
    }

    fn format_default(comptime T: type, comptime val: T) []const u8 {
        return switch (@typeInfo(T)) {
            .bool => if (val) "true" else "false",
            .int, .comptime_int, .float, .comptime_float => std.fmt.comptimePrint("{d}", .{val}),
            .optional => if (val) |v| format_default(@TypeOf(v), v) else "null",
            .@"enum" => "." ++ @tagName(val),
            .pointer => |p| if (p.size == .slice)
                if (p.child == u8)
                    std.fmt.comptimePrint("\"{s}\"", .{val})
                else if (val.len == 0)
                    "[]"
                else
                    "..."
            else
                "default",
            else => "default",
        };
    }

    fn arguments(comptime T: type) []const u8 {
        const S = switch (@typeInfo(T)) {
            .@"struct" => |S| S,
            else => @compileError(
                "argument container must be a struct, found " ++
                    @typeName(T),
            ),
        };

        if (S.field_names.len == 0)
            return "";

        var out: []const u8 = "";

        for (S.field_names, S.field_types, S.field_attrs) |field_name, field_type, field_attrs| {
            if (is_hidden(T, field_name, field_type))
                continue;

            var arg_line: []const u8 = field_name;
            if (field_attrs.defaultValue(field_type)) |def|
                arg_line = arg_line ++ " [" ++ format_default(field_type, def) ++ "]";

            out = out ++ "  " ++ pad_right(arg_line, 22);

            if (docstring_arg(T, field_name)) |description| {
                out = out ++ description;
            }

            out = out ++ "\n";
        }

        return out;
    }

    pub fn docstring(comptime T: type) ?[]const u8 {
        return comptime switch (@typeInfo(T)) {
            .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "doc"))
                @field(T, "doc")
            else
                null,
            else => null,
        };
    }

    pub fn docstring_arg(
        comptime T: type,
        comptime name: []const u8,
    ) ?[]const u8 {
        return comptime switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "doc_" ++ name))
                @field(T, "doc_" ++ name)
            else
                null,
            else => null,
        };
    }

    fn type_name(comptime T: type) []const u8 {
        return comptime switch (@typeInfo(T)) {
            .pointer => |P| switch (P.size) {
                .slice => "[]" ++ type_name(P.child),
                else => "*" ++ type_name(P.child),
            },
            .array => |A| std.fmt.comptimePrint("[{}]{s}", .{
                A.len,
                type_name(A.child),
            }),
            .optional => |O| "?" ++ type_name(O.child),
            else => @typeName(T),
        };
    }
};

pub fn doc_path(comptime prog_name: []const u8, comptime T: type, path: []const []const u8) []const u8 {
    if (path.len == 0)
        return doc(prog_name, T);
    switch (@typeInfo(T)) {
        .@"union" => |U| {
            inline for (U.field_names, U.field_types) |field_name, field_type|
                if (flag_matches(field_name, path[0]))
                    return doc_path(
                        if (prog_name.len > 0) prog_name ++ " " ++ field_name else field_name,
                        field_type,
                        path[1..],
                    );

            return doc(prog_name, T);
        },
        else => return doc(prog_name, T),
    }
}

pub const SocketAddr = struct {
    host: []const u8,
    port: ?u16 = null,

    pub fn argz_parse(_: std.mem.Allocator, _: ?std.Io, str: []const u8) anyerror!@This() {
        if (str.len > 0 and str[0] == '[') {
            if (std.mem.indexOfScalar(u8, str, ']')) |close_bracket| {
                const host = str[1..close_bracket];
                if (close_bracket + 1 < str.len and str[close_bracket + 1] == ':') {
                    const port = try std.fmt.parseInt(u16, str[close_bracket + 2 ..], 10);
                    return .{ .host = host, .port = port };
                }
                return .{ .host = host, .port = null };
            }
        }
        if (std.mem.lastIndexOfScalar(u8, str, ':')) |colon| {
            if (std.mem.indexOfScalar(u8, str[0..colon], ':') == null) {
                const port_str = str[colon + 1 ..];
                if (std.fmt.parseInt(u16, port_str, 10)) |port| {
                    return .{
                        .host = str[0..colon],
                        .port = port,
                    };
                } else |_| {}
            }
        }
        return .{
            .host = str,
            .port = null,
        };
    }
    pub fn ip_address(self: @This()) !std.Io.net.IpAddress {
        return try .parse(self.host, self.port orelse 0);
    }
};

pub const ExistingPath = struct {
    value: []const u8,
    pub fn argz_parse(_: std.mem.Allocator, io: ?std.Io, str: []const u8) anyerror!@This() {
        if (io) |i|
            std.Io.Dir.cwd().access(i, str, .{}) catch return error.FileNotFound
        else
            return error.ArgzParseNeedsIo;

        return .{
            .value = str,
        };
    }
};

pub const Duration = struct {
    ns: i96,

    pub fn from_ms(ms: i96) @This() {
        return .{ .ns = ms * std.time.ns_per_ms };
    }

    pub fn to_io(self: @This()) std.Io.Duration {
        return .{ .nanoseconds = self.ns };
    }

    pub fn parse(raw: []const u8) !@This() {
        if (raw.len == 0)
            return error.InvalidArgument;
        var rest = raw;
        const neg = if (rest[0] == '-') blk: {
            rest = rest[1..];
            break :blk true;
        } else if (rest[0] == '+') blk: {
            rest = rest[1..];
            break :blk false;
        } else false;

        if (rest.len == 0)
            return error.InvalidArgument;
        if (std.mem.eql(u8, rest, "0"))
            return .{ .ns = 0 };

        var total: i96 = 0;
        var idx: usize = 0;
        while (idx < rest.len) {
            const num_start = idx;
            while (idx < rest.len and std.ascii.isDigit(rest[idx]))
                idx += 1;
            if (idx == num_start or idx >= rest.len)
                return error.InvalidArgument;

            const num = std.fmt.parseInt(i96, rest[num_start..idx], 10) catch return error.InvalidArgument;

            const unit_start = idx;
            while (idx < rest.len and std.ascii.isAlphabetic(rest[idx]))
                idx += 1;
            const unit = rest[unit_start..idx];
            const mult: i96 = if (std.mem.eql(u8, unit, "ns"))
                1
            else if (std.mem.eql(u8, unit, "us"))
                std.time.ns_per_us
            else if (std.mem.eql(u8, unit, "ms"))
                std.time.ns_per_ms
            else if (std.mem.eql(u8, unit, "s"))
                std.time.ns_per_s
            else if (std.mem.eql(u8, unit, "m"))
                std.time.ns_per_min
            else if (std.mem.eql(u8, unit, "h"))
                std.time.ns_per_hour
            else if (std.mem.eql(u8, unit, "d"))
                std.time.ns_per_day
            else if (std.mem.eql(u8, unit, "w"))
                std.time.ns_per_week
            else
                return error.InvalidArgument;

            total = std.math.add(i96, total, std.math.mul(i96, num, mult) catch return error.InvalidArgument) catch return error.InvalidArgument;
        }

        return .{ .ns = if (neg) -total else total };
    }

    pub fn argz_parse(_: std.mem.Allocator, _: ?std.Io, val: []const u8) !@This() {
        return try .parse(val);
    }
};

pub const Timestamp = union(enum) {
    epoch,
    now,
    relative: Duration,
    absolute: std.Io.Timestamp,

    pub fn argz_parse(_: std.mem.Allocator, _: ?std.Io, raw: []const u8) !@This() {
        if (std.mem.eql(u8, raw, "earliest") or std.mem.eql(u8, raw, "epoch"))
            return .epoch;
        if (std.mem.eql(u8, raw, "now"))
            return .now;
        if (raw.len >= 2 and raw[0] == '@') {
            const secs = std.fmt.parseInt(i64, raw[1..], 10) catch return error.InvalidArgument;
            if (secs < 0)
                return error.InvalidArgument;
            return .{ .absolute = .{ .nanoseconds = @as(i96, secs) * std.time.ns_per_s } };
        }
        if (raw.len >= 2 and (raw[0] == '-' or raw[0] == '+'))
            return .{ .relative = try Duration.parse(raw) };

        const val = if (raw.len > 0 and raw[raw.len - 1] == 'Z')
            raw[0 .. raw.len - 1]
        else
            raw;

        if (val.len != 10 and val.len != 16 and val.len != 19)
            return error.InvalidArgument;
        if (val[4] != '-' or val[7] != '-')
            return error.InvalidArgument;

        const year = std.fmt.parseInt(i32, val[0..4], 10) catch return error.InvalidArgument;
        const month = std.fmt.parseInt(u32, val[5..7], 10) catch return error.InvalidArgument;
        const day = std.fmt.parseInt(u32, val[8..10], 10) catch return error.InvalidArgument;

        var hour: u64 = 0;
        var min: u64 = 0;
        var sec: u64 = 0;
        if (val.len >= 16) {
            if ((val[10] != 'T' and val[10] != ' ') or val[13] != ':')
                return error.InvalidArgument;
            hour = std.fmt.parseInt(u64, val[11..13], 10) catch return error.InvalidArgument;
            min = std.fmt.parseInt(u64, val[14..16], 10) catch return error.InvalidArgument;
        }
        if (val.len == 19) {
            if (val[16] != ':')
                return error.InvalidArgument;
            sec = std.fmt.parseInt(u64, val[17..19], 10) catch return error.InvalidArgument;
        }

        if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or min > 59 or sec > 59)
            return error.InvalidArgument;

        const y: i64 = if (month <= 2) year - 1 else year;
        const era: i64 = @divFloor(y, 400);
        const yoe: i64 = y - era * 400;
        const m: i64 = month;
        const doy: i64 = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
        const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
        const days: i64 = era * 146097 + doe - 719468;
        if (days < 0)
            return error.InvalidArgument;

        const epoch_secs: i96 = @as(i96, days) * 86400 + @as(i96, @intCast(hour * 3600 + min * 60 + sec));
        return .{ .absolute = .{ .nanoseconds = epoch_secs * std.time.ns_per_s } };
    }

    pub fn resolve(self: @This(), io: std.Io) std.Io.Timestamp {
        return switch (self) {
            .epoch => .{ .nanoseconds = 0 },
            .now => std.Io.Clock.now(.real, io),
            .relative => |d| .{ .nanoseconds = @max(0, std.Io.Clock.now(.real, io).nanoseconds + d.ns) },
            .absolute => |ts| ts,
        };
    }
};
