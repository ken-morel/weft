const std = @import("std");

const domain = @import("../domain/domain.zig");
const Task = @import("../domain/Task.zig");
const Weft = @import("../domain/Weft.zig");
const ClientInstall = @import("ClientInstall.zig");
const Deployment = @import("Deployment.zig");
const Project = @import("Project.zig");
const Step = @import("Step.zig");
const log = std.log.scoped(.check);

fn isValidWorkspaceName(str: []const u8) bool {
    return str.len > 0 and
        std.ascii.isAlphabetic(str[0]) and
        for (str[1..]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.')
                break false;
        } else true;
}

fn isValidMountPath(path: []const u8) bool {
    if (path.len == 0)
        return false;
    if (path[0] == '/' or path[0] == '.')
        return false;
    var iter = std.mem.splitScalar(u8, path, '/');
    while (iter.next()) |part| {
        if (std.mem.eql(u8, part, ".."))
            return false;
    }
    return true;
}

fn isValidRelativePath(path: []const u8) bool {
    if (path.len == 0)
        return false;
    if (path[0] == '/')
        return false;
    if (std.mem.eql(u8, path, ".."))
        return false;
    if (std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, "../"))
        return false;
    var iter = std.mem.splitScalar(u8, path, '/');
    while (iter.next()) |part| {
        if (std.mem.eql(u8, part, ".."))
            return false;
    }
    return true;
}

fn checkModePrefix(config: Weft, raw: []const u8, owner: []const u8, kind: []const u8, warnings: *usize) void {
    if (std.mem.findScalar(u8, raw, ':')) |sep| {
        const mode = raw[0..sep];
        if (!config.hasMode(mode)) {
            log.warn("{s}: {s} '{s}' references unknown mode '{s}'", .{ owner, kind, raw, mode });
            warnings.* += 1;
        }
    }
}

fn checkCycle(
    alloc: std.mem.Allocator,
    config: Weft,
    pipeline: Weft.Pipeline,
    stack: *std.ArrayList([]const u8),
) !bool {
    for (stack.items) |name|
        if (std.mem.eql(u8, name, pipeline.name))
            return true;

    try stack.append(alloc, pipeline.name);
    defer _ = stack.pop();

    for (pipeline.in) |raw_input| {
        const input = Weft.stripMode(null, raw_input) orelse raw_input;
        if (Weft.isSourceArtifact(input))
            continue
        else for (config.pipelines.items) |other|
            if (other.produces(input))
                if (try checkCycle(alloc, config, other, stack))
                    return true;
    }

    return false;
}

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    project: Project,
    inst: ?*const ClientInstall,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const config = project.getConfigLeaky(alloc, io) catch |err| {
        if (err == error.Canceled or err == error.OutOfMemory)
            return err;
        log.err("failed to parse weft/weft.zon: {s}", .{@errorName(err)});
        return error.InvalidConfig;
    };

    var errors: usize = 0;
    var warnings: usize = 0;

    if (!isValidWorkspaceName(config.workspace)) {
        log.err("workspace name '{s}' is invalid (must start with a letter and contain only letters, numbers, '_', and '.')", .{config.workspace});
        errors += 1;
    }

    const sources = config.getSources();
    for (sources, 0..) |s1, idx|
        for (sources[idx + 1 ..]) |s2|
            if (std.mem.eql(u8, s1.@"0", s2.@"0")) {
                log.err("duplicate source name found: '{s}'", .{s1.@"0"});
                errors += 1;
            };

    for (sources) |src_entry| {
        const nl = std.mem.findScalar(u8, src_entry.@"1", '\n');
        const root = std.mem.trim(u8, if (nl) |i| src_entry.@"1"[0..i] else src_entry.@"1", " \t\r");
        if (!isValidRelativePath(root)) {
            log.err("source '{s}' path '{s}' must be relative (cannot start with '..' or '/')", .{ src_entry.@"0", root });
            errors += 1;
        }
        project.dir.access(io, root, .{}) catch |err| {
            if (err == error.Canceled)
                return error.Canceled;
            log.warn("source '{s}' at '{s}': {any}", .{ src_entry.@"0", root, err });
            warnings += 1;
        };
    }

    for (config.environments.items, 0..) |e1, idx|
        for (config.environments.items[idx + 1 ..]) |e2|
            if (std.mem.eql(u8, e1.name, e2.name)) {
                log.err("duplicate environment name found: '{s}'", .{e1.name});
                errors += 1;
            };

    for (config.environments.items) |env| {
        for (env.uses) |raw_use| {
            checkModePrefix(config, raw_use, env.name, ".uses", &warnings);
            const use_name = Weft.stripMode(null, raw_use) orelse raw_use;
            for (config.environments.items) |e| {
                if (std.mem.eql(u8, e.name, use_name))
                    break;
            } else {
                log.err("environment '{s}': referenced environment '{s}' not defined in .environments", .{ env.name, raw_use });
                errors += 1;
            }
        }

        for (env.mounts) |m| {
            const raw_target, const mode, const source = m;
            const target = Weft.stripMode(null, raw_target) orelse raw_target;
            if (!isValidMountPath(target)) {
                log.err("environment '{s}': .mounts target '{s}' must be a relative path and cannot start with '.' or '/'", .{ env.name, raw_target });
                errors += 1;
            }
            if (mode != .tmpfs and !isValidMountPath(source)) {
                log.err("environment '{s}': .mounts source '{s}' must be a relative path and cannot start with '.' or '/'", .{ env.name, source });
                errors += 1;
            }
        }
    }

    for (config.remotes.items, 0..) |r1, idx|
        for (config.remotes.items[idx + 1 ..]) |r2|
            if (std.mem.eql(u8, r1.name, r2.name)) {
                log.err("duplicate remote name found: '{s}'", .{r1.name});
                errors += 1;
            };

    const client_cfg = if (inst) |i|
        try i.readConfigLeaky(gpa, alloc, io)
    else
        null;

    for (config.remotes.items) |r| {
        const raw_addr = if (r.address) |addr| addr else blk: {
            if (client_cfg) |cfg|
                if (cfg.remotes.get(r.name)) |addr|
                    break :blk addr;

            log.warn("remote '{s}': address is not specified in weft.zon and not configured in client.zon", .{r.name});
            warnings += 1;
            break :blk null;
        };

        if (raw_addr) |addr|
            if (addr.len > 0 and (addr[0] == '!' or addr[0] == '~')) {
                const cmd_str = std.mem.trim(u8, addr[1..], " \t");
                var iter = std.mem.tokenizeScalar(u8, cmd_str, ' ');
                if (iter.next()) |script_name| {
                    const located = if (inst) |i|
                        (try i.locateScript(alloc, io, script_name)) != null
                    else
                        false;
                    if (!located) {
                        if (try project.locateScript(alloc, io, script_name)) |sp| {
                            alloc.free(sp);
                        } else if (project.dir.access(io, script_name, .{})) |_| {} else |err| {
                            if (err == error.Canceled)
                                return error.Canceled;
                            log.err("remote '{s}': connection script '{s}' not found in client config, weft/, or project directory", .{ r.name, script_name });
                            errors += 1;
                        }
                    }
                } else {
                    log.err("remote '{s}': command is empty after '{c}'", .{ r.name, addr[0] });
                    errors += 1;
                }
            };
    }

    for (config.pipelines.items, 0..) |p1, idx|
        for (config.pipelines.items[idx + 1 ..]) |p2|
            if (std.mem.eql(u8, p1.name, p2.name)) {
                log.err("duplicate pipeline name found: '{s}'", .{p1.name});
                errors += 1;
            };

    for (config.pipelines.items, 0..) |p1, idx| {
        const p1_outs: []const []const u8 = p1.out orelse &.{p1.name};
        for (config.pipelines.items[idx + 1 ..]) |p2| {
            const p2_outs: []const []const u8 = p2.out orelse &.{p2.name};
            for (p1_outs) |out1| {
                for (p2_outs) |out2| {
                    if (std.mem.eql(u8, out1, out2)) {
                        log.err("pipelines '{s}' and '{s}' both produce output '{s}'", .{ p1.name, p2.name, out1 });
                        errors += 1;
                    }
                }
            }
        }
    }

    var cycle_stack: std.ArrayList([]const u8) = .empty;
    defer cycle_stack.deinit(alloc);

    for (config.pipelines.items) |pipeline| {
        if (!Step.isValidName(pipeline.name)) {
            log.err("pipeline name '{s}' is invalid (must start with a letter and contain only letters, numbers, and '_')", .{pipeline.name});
            errors += 1;
        }

        for (pipeline.in) |raw_input| {
            checkModePrefix(config, raw_input, pipeline.name, ".in", &warnings);
            const input = Weft.stripMode(null, raw_input) orelse raw_input;
            if (Weft.isSourceArtifact(input)) {
                const req_src = input[1..];
                for (sources) |src_entry| {
                    if (std.mem.eql(u8, src_entry.@"0", req_src))
                        break;
                } else {
                    log.err("pipeline '{s}': input '{s}' references source '{s}' not defined in .sources", .{
                        pipeline.name,
                        raw_input,
                        req_src,
                    });
                    errors += 1;
                }
            } else {
                const produced = produced: for (config.pipelines.items) |*other| {
                    const outs = other.out orelse &.{other.name};
                    for (outs) |raw_out| {
                        const out = Weft.stripMode(null, raw_out) orelse raw_out;
                        if (std.mem.eql(u8, out, input))
                            break :produced true;
                    }
                } else false;

                if (!produced) {
                    log.err("pipeline '{s}': input '{s}' is not produced by any pipeline", .{
                        pipeline.name,
                        raw_input,
                    });
                    errors += 1;
                }
            }
        }

        cycle_stack.clearRetainingCapacity();
        if (try checkCycle(alloc, config, pipeline, &cycle_stack)) {
            log.err("pipeline '{s}': cyclic dependency detected", .{pipeline.name});
            errors += 1;
        }

        if (pipeline.on) |on_list| {
            for (on_list) |target| {
                const found = for (config.remotes.items) |r| {
                    if (Weft.remoteHasGroup(r, target))
                        break true;
                } else false;

                if (!found) {
                    log.err("pipeline '{s}': .on group '{s}' does not match any remote group", .{ pipeline.name, target });
                    errors += 1;
                }
            }
        }

        for (pipeline.env.uses) |raw_use| {
            checkModePrefix(config, raw_use, pipeline.name, ".env.uses", &warnings);
            const env_name = Weft.stripMode(null, raw_use) orelse raw_use;
            for (config.environments.items) |e| {
                if (std.mem.eql(u8, e.name, env_name))
                    break;
            } else {
                log.err("pipeline '{s}': referenced environment '{s}' not defined in .environments", .{ pipeline.name, raw_use });
                errors += 1;
            }
        }

        for (pipeline.keep.items) |k| {
            checkModePrefix(config, k.@"0", pipeline.name, ".keep", &warnings);
            const keep_name = Weft.stripMode(null, k.@"0") orelse k.@"0";
            if (!domain.isValidName(keep_name, false)) {
                log.err("pipeline '{s}': .keep name '{s}' is invalid (must contain only letters, numbers, '_', and '.')", .{ pipeline.name, keep_name });
                errors += 1;
            }
            if (!isValidRelativePath(k.@"1")) {
                log.err("pipeline '{s}': .keep path '{s}' must be a relative path and cannot start with '.' or '/'", .{ pipeline.name, k.@"1" });
                errors += 1;
            }
        }

        if (pipeline.service) |svc| {
            const ready_secs = switch (svc.ready) {
                .after, .within => |s| s,
            };
            if (ready_secs == 0) {
                log.warn("pipeline '{s}': .service.ready duration is 0s", .{pipeline.name});
                warnings += 1;
            }
            if (pipeline.timeout) |t|
                if (t <= ready_secs) {
                    log.warn("pipeline '{s}': .timeout ({d}s) is <= .service.ready ({d}s)", .{ pipeline.name, t, ready_secs });
                    warnings += 1;
                };
            if (pipeline.run) |r| {
                if (r == .nothing) {
                    log.warn("pipeline '{s}': .service has no effect when .run = .nothing", .{pipeline.name});
                    warnings += 1;
                }
            }
            if (svc.siblings == .ready and pipeline.sibling.then == .ignore) {
                log.warn("pipeline '{s}': .service.siblings = .ready has no effect when .sibling.then = .ignore", .{pipeline.name});
                warnings += 1;
            }
        }

        for (pipeline.env.mounts) |m| {
            const raw_target, const mode, const source = m;
            const target = Weft.stripMode(null, raw_target) orelse raw_target;
            if (!isValidMountPath(target)) {
                log.err("pipeline '{s}': .env.mounts target '{s}' must be a relative path and cannot start with '.' or '/'", .{ pipeline.name, raw_target });
                errors += 1;
            }
            if (mode != .tmpfs and !isValidMountPath(source)) {
                log.err("pipeline '{s}': .env.mounts source '{s}' must be a relative path and cannot start with '.' or '/'", .{ pipeline.name, source });
                errors += 1;
            }
        }
    }

    for (config.pipelines.items) |*pipeline|
        if (pipeline.run) |p_run|
            switch (p_run) {
                .script => |script_str| {
                    if (script_str.len == 0) {
                        log.err("pipeline '{s}': .run.script cannot be empty", .{pipeline.name});
                        errors += 1;
                    } else if (!std.mem.startsWith(u8, script_str, "#!")) {
                        log.err("pipeline '{s}': .run.script must start with a '#!' shebang", .{pipeline.name});
                        errors += 1;
                    }
                },
                .nothing => {},
                .file => |custom| {
                    if (try project.locateScript(alloc, io, custom)) |sp| {
                        defer alloc.free(sp);
                        var file = std.Io.Dir.openFileAbsolute(io, sp, .{}) catch |err| {
                            if (err == error.Canceled)
                                return error.Canceled;
                            log.err("pipeline '{s}': failed to open script at '{s}': {s}", .{ pipeline.name, sp, @errorName(err) });
                            errors += 1;
                            continue;
                        };
                        defer file.close(io);

                        var header: [2]u8 = undefined;
                        const n = file.readPositionalAll(io, &header, 0) catch |err|
                            if (err == error.Canceled)
                                return error.Canceled
                            else
                                0;
                        if (n < 2 or !std.mem.eql(u8, &header, "#!")) {
                            log.warn("pipeline '{s}': script '{s}' does not have a #! shebang", .{ pipeline.name, sp });
                            warnings += 1;
                        }
                    } else {
                        log.err("custom script '{s}' not found in weft/ for pipeline '{s}'", .{ custom, pipeline.name });
                        errors += 1;
                    }
                },
            }
        else {
            if (try project.locateScript(alloc, io, pipeline.name)) |sp| {
                defer alloc.free(sp);
                var file = std.Io.Dir.openFileAbsolute(io, sp, .{}) catch |err| {
                    if (err == error.Canceled)
                        return error.Canceled;
                    log.err("pipeline '{s}': failed to open script at '{s}': {s}", .{ pipeline.name, sp, @errorName(err) });
                    errors += 1;
                    continue;
                };
                defer file.close(io);

                var header: [2]u8 = undefined;
                const n = file.readPositionalAll(io, &header, 0) catch |err|
                    if (err == error.Canceled)
                        return error.Canceled
                    else
                        0;
                if (n < 2 or !std.mem.eql(u8, &header, "#!")) {
                    log.warn("pipeline '{s}': script '{s}' does not have a #! shebang", .{ pipeline.name, sp });
                    warnings += 1;
                }
            } else {
                log.err("no script found in weft/ matching pipeline '{s}' or '{s}.*'", .{ pipeline.name, pipeline.name });
                errors += 1;
            }
        };

    for (config.modes) |mode| {
        for (config.pipelines.items) |*pipeline| {
            var p_arena: std.heap.ArenaAllocator = .init(gpa);
            defer p_arena.deinit();
            _ = Task.Plan.resolveLeaky(
                gpa,
                p_arena.allocator(),
                io,
                &config,
                pipeline,
                undefined,
                mode,
                project.env,
                "",
            ) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory)
                    return err;
                errors += 1;
            };
        }
    }

    if (errors > 0) {
        log.err("check failed with {d} error(s) and {d} warning(s)", .{ errors, warnings });
        return error.CheckFailed;
    }
    if (warnings > 0)
        log.warn("check passed with {d} warning(s)", .{warnings});
}
