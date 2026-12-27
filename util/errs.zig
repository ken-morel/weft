const std = @import("std");
const root = @import("root");

pub const Options = struct {
    fatal: type = error{ Canceled, OutOfMemory },
};

pub const options: Options = if (@hasDecl(root, "errs_options"))
    root.errs_options
else
    .{};

pub const Fatal = options.fatal;

fn ErrSet(comptime T: type) type {
    return @typeInfo(T).error_union.error_set;
}

fn Payload(comptime T: type) type {
    return @typeInfo(T).error_union.payload;
}

fn assertNoFatal(comptime Drop: type) void {
    const drop_names = @typeInfo(Drop).error_set.error_names orelse
        @compileError("cannot ignore anyerror");
    const fatal_names = @typeInfo(Fatal).error_set.error_names orelse
        @compileError("Fatal cannot be anyerror");
    inline for (drop_names) |dn|
        inline for (fatal_names) |fn_|
            if (std.mem.eql(u8, dn, fn_))
                @compileError("cannot ignore fatal error: error." ++ dn);
}

fn matchError(comptime Set: type, err: anytype) bool {
    const names = @typeInfo(Set).error_set.error_names orelse return true;
    inline for (names) |name|
        if (err == @field(anyerror, name))
            return true;
    return false;
}

pub inline fn swallow(val: anytype) Fatal!?Payload(@TypeOf(val)) {
    return val catch |err|
        if (matchError(Fatal, err))
            @errorCast(err)
        else
            null;
}

pub inline fn swallowExcept(val: anytype, comptime Keep: type) (Fatal || Keep)!?Payload(@TypeOf(val)) {
    return val catch |err|
        if (matchError(Fatal || Keep, err))
            @errorCast(err)
        else
            null;
}

pub inline fn ignore(val: anytype, comptime Drop: type) ErrSet(@TypeOf(val))!?Payload(@TypeOf(val)) {
    comptime assertNoFatal(Drop);
    return val catch |err|
        if (matchError(Drop, err))
            null
        else
            err;
}

pub inline fn nonFatal(err: anytype) Fatal!void {
    if (matchError(Fatal, err))
        return @errorCast(err);
}

pub inline fn warn(
    comptime log: type,
    val: anytype,
    comptime fmt: []const u8,
    args: anytype,
) Fatal!?Payload(@TypeOf(val)) {
    return val catch |err| {
        try nonFatal(err);
        log.warn(fmt ++ ": {any}", args ++ .{err});
        return null;
    };
}

pub inline fn warnIgnore(
    comptime log: type,
    val: anytype,
    comptime Drop: type,
    comptime fmt: []const u8,
    args: anytype,
) Fatal!?Payload(@TypeOf(val)) {
    comptime assertNoFatal(Drop);
    return val catch |err| {
        try nonFatal(err);
        if (!matchError(Drop, err))
            log.warn(fmt ++ ": {any}", args ++ .{err});
        return null;
    };
}
