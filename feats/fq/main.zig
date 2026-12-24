// fq — terse file query for agent exploration (skips .git, target, node_modules, zig-out).
//
//   fq [DIR] [--ext EXT] [--match SUBSTR] [--max N]
//
// One path per line, deterministic output, zero prose.

const std = @import("std");
const feat = @import("lib/feat.zig");

const DEFAULT_MAX: usize = 200;

fn shouldSkipDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".zig-cache");
}

fn matches(path: []const u8, ext: ?[]const u8, needle: ?[]const u8) bool {
    if (ext) |e| {
        const want = if (std.mem.startsWith(u8, e, ".")) e else e;
        if (std.mem.startsWith(u8, e, ".")) {
            if (!std.mem.endsWith(u8, path, want)) return false;
        } else {
            if (!std.mem.endsWith(u8, path, want)) return false;
            if (path.len > want.len and path[path.len - want.len - 1] != '.') return false;
        }
    }
    if (needle) |n| {
        if (std.mem.indexOf(u8, path, n) == null) return false;
    }
    return true;
}

fn walk(
    arena: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    ext: ?[]const u8,
    needle: ?[]const u8,
    max: usize,
    count: *usize,
) void {
    if (count.* >= max) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (count.* < max) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.name.len == 0) continue;
        const full = if (std.mem.eql(u8, dir_path, "."))
            arena.dupe(u8, entry.name) catch return
        else
            std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name }) catch return;

        switch (entry.kind) {
            .directory => {
                if (!shouldSkipDir(entry.name)) {
                    walk(arena, io, full, ext, needle, max, count);
                }
            },
            .file => {
                if (matches(full, ext, needle)) {
                    _ = feat.print(io, "{s}\n", .{full});
                    count.* += 1;
                }
            },
            else => {},
        }
    }
}

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return feat.EXIT_FAIL;

    var root: []const u8 = ".";
    var ext: ?[]const u8 = null;
    var needle: ?[]const u8 = null;
    var max: usize = DEFAULT_MAX;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--ext") and i + 1 < args.len) {
            i += 1;
            ext = args[i];
        } else if (std.mem.eql(u8, a, "--match") and i + 1 < args.len) {
            i += 1;
            needle = args[i];
        } else if (std.mem.eql(u8, a, "--max") and i + 1 < args.len) {
            i += 1;
            max = std.fmt.parseInt(usize, args[i], 10) catch {
                _ = feat.err(io, "fq: invalid --max integer\n");
                return feat.EXIT_USAGE;
            };
        } else if (!std.mem.startsWith(u8, a, "-")) {
            root = a;
        } else {
            _ = feat.err(io, "fq: usage: fq [DIR] [--ext EXT] [--match SUBSTR] [--max N]\n");
            return feat.EXIT_USAGE;
        }
    }

    var count: usize = 0;
    walk(arena, io, root, ext, needle, max, &count);
    return feat.EXIT_OK;
}
