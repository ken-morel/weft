const std = @import("std");
const plugin = @import("plugin.zig");

pub const list = .{
    .port = @import("plugins/port.zig"),
};

pub const Argz = union(enum) {
    pub const doc = "Run, install, or manage built-in weft plugins";
    port: list.port.Argz,
};

pub fn handle(gpa: std.mem.Allocator, io: std.Io, cmd: Argz) !void {
    switch (cmd) {
        inline else => |sub, tag| {
            const name = @tagName(tag);
            const P = @field(list, name);
            switch (sub) {
                inline else => |extra, sub_tag| if (sub_tag == .run)
                    try plugin.Plugin(P).runStdio(gpa, io)
                else if (sub_tag == .install)
                    try plugin.install(gpa, io, name)
                else if (sub_tag == .uninstall)
                    try plugin.uninstall(gpa, io, name)
                else
                    try P.handleCmd(gpa, io, extra),
            }
        },
    }
}
