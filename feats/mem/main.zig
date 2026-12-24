// mem — single-writer bounded persistent memory shared with SakanaCode.
//
// Zero Python, zero libc. Matches SakanaCode `core/src/bounded_memory.rs`:
//   - `~/.zish/memory/USER.md` (1,375 chars) — read-only to workers
//   - `~/.zish/memory/ensembles/<id>/MEMORY.md` (2,200 chars) — fail-loud cap
//
//   mem get <user|id>    print contents (empty if absent)
//   mem put <id>         read stdin, reject > 2,200 chars or reserved `user`, atomic write
//   mem info <user|id>   print chars=<N> limit=<L> path=<P>

const std = @import("std");
const feat = @import("lib/feat.zig");

const USER_MAX_CHARS: usize = 1375;
const MEMORY_MAX_CHARS: usize = 2200;
const MAX_READ_BYTES: usize = 64 * 1024;

fn zishHome(arena: std.mem.Allocator, io: std.Io) ?[]const u8 {
    if (feat.env(arena, io, "ZISH_HOME")) |p| {
        if (p.len > 0) return p;
    }
    const home = feat.env(arena, io, "HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.allocPrint(arena, "{s}/.zish", .{home}) catch null;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    if (std.mem.indexOfScalar(u8, id, '/') != null) return false;
    if (std.mem.indexOf(u8, id, "..") != null) return false;
    if (std.mem.indexOfScalar(u8, id, 0) != null) return false;
    return true;
}

fn countChars(bytes: []const u8) !usize {
    return try std.unicode.utf8CountCodepoints(bytes);
}

fn targetDirAndFile(
    arena: std.mem.Allocator,
    root: []const u8,
    id: []const u8,
) !struct { dir: []const u8, file: []const u8, tmp: []const u8, limit: usize } {
    if (std.mem.eql(u8, id, "user")) {
        const dir = try std.fmt.allocPrint(arena, "{s}/memory", .{root});
        const file = try std.fmt.allocPrint(arena, "{s}/USER.md", .{dir});
        const tmp = try std.fmt.allocPrint(arena, "{s}/.USER.md.tmp", .{dir});
        return .{ .dir = dir, .file = file, .tmp = tmp, .limit = USER_MAX_CHARS };
    }
    if (!validId(id)) return error.InvalidId;
    const dir = try std.fmt.allocPrint(arena, "{s}/memory/ensembles/{s}", .{ root, id });
    const file = try std.fmt.allocPrint(arena, "{s}/MEMORY.md", .{dir});
    const tmp = try std.fmt.allocPrint(arena, "{s}/.MEMORY.md.tmp", .{dir});
    return .{ .dir = dir, .file = file, .tmp = tmp, .limit = MEMORY_MAX_CHARS };
}

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return feat.EXIT_FAIL;

    if (args.len < 3) {
        _ = feat.err(io, "usage: mem <get|put|info> <user|id>\n");
        return feat.EXIT_USAGE;
    }

    const cmd = args[1];
    const id = args[2];
    const root = zishHome(arena, io) orelse {
        _ = feat.err(io, "mem: HOME/ZISH_HOME not set\n");
        return feat.EXIT_FAIL;
    };

    const target = targetDirAndFile(arena, root, id) catch {
        _ = feat.err(io, "mem: invalid ensemble id\n");
        return feat.EXIT_USAGE;
    };

    if (std.mem.eql(u8, cmd, "get")) {
        const data = feat.readFile(arena, io, target.file, MAX_READ_BYTES) catch return feat.EXIT_OK;
        _ = feat.out(io, data);
        return feat.EXIT_OK;
    }

    if (std.mem.eql(u8, cmd, "info")) {
        const data = feat.readFile(arena, io, target.file, MAX_READ_BYTES) catch "";
        const chars = countChars(data) catch data.len;
        _ = feat.print(io, "chars={d} limit={d} path={s}\n", .{ chars, target.limit, target.file });
        return feat.EXIT_OK;
    }

    if (std.mem.eql(u8, cmd, "put")) {
        if (std.mem.eql(u8, id, "user")) {
            _ = feat.err(io, "mem put: USER.md is read-only to workers\n");
            return feat.EXIT_USAGE;
        }
        const data = feat.slurpStdin(arena, io) catch {
            _ = feat.err(io, "mem put: failed to read stdin\n");
            return feat.EXIT_FAIL;
        };
        const chars = countChars(data) catch {
            _ = feat.err(io, "mem put: input is not valid UTF-8\n");
            return feat.EXIT_USAGE;
        };
        if (chars > target.limit) {
            _ = feat.eprint(io, "mem put: exceeds cap ({d} > {d} chars); existing file preserved\n", .{ chars, target.limit });
            return feat.EXIT_USAGE;
        }
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, target.dir) catch {
            _ = feat.err(io, "mem put: failed to create memory directory\n");
            return feat.EXIT_FAIL;
        };
        var f = cwd.createFile(io, target.tmp, .{ .truncate = true }) catch {
            _ = feat.err(io, "mem put: failed to create temp file\n");
            return feat.EXIT_FAIL;
        };
        f.writeStreamingAll(io, data) catch {
            f.close(io);
            _ = feat.err(io, "mem put: write failed\n");
            return feat.EXIT_FAIL;
        };
        f.sync(io) catch {
            f.close(io);
            _ = feat.err(io, "mem put: sync failed\n");
            return feat.EXIT_FAIL;
        };
        f.close(io);
        cwd.rename(target.tmp, cwd, target.file, io) catch {
            _ = feat.err(io, "mem put: atomic rename failed\n");
            return feat.EXIT_FAIL;
        };
        _ = feat.print(io, "ok chars={d} limit={d}\n", .{ chars, target.limit });
        return feat.EXIT_OK;
    }

    _ = feat.err(io, "mem: unknown subcommand (use get|put|info)\n");
    return feat.EXIT_USAGE;
}
