const std = @import("std");
const plugin = @import("plugin.zig");

pub const list = struct {
    const port = @import("plugins/Port.zig");
    const secrets = @import("plugins/Secrets.zig");
    const cache = @import("plugins/Cache.zig");
};

pub const Argz = union(enum) {
    pub const doc = "Run, install, or manage built-in weft plugins";
    port: list.port.Argz,
    secrets: list.secrets.Argz,
    cache: list.cache.Argz,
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
                    try plugin.installBuiltin(P, gpa, io)
                else
                    try P.handleCmd(gpa, io, extra),
            }
        },
    }
}
