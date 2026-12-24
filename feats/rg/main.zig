// rg — terse literal line search for agent exploration (skips .git, target, node_modules, zig-out).
//
//   rg PATTERN [DIR|FILE] [--ext EXT] [-i] [--max N]
//
// Emits deterministic `path:line:text` lines capped by `--max` (default 80)
// so searches never blow a local KV cache.

const std = @import("std");
const feat = @import("lib/feat.zig");

const DEFAULT_MAX: usize = 80;
const MAX_FILE: usize = 2 * 1024 * 1024;
const MAX_LINE_OUT: usize = 200;

fn shouldSkipDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".zig-cache");
}

fn matchExt(path: []const u8, ext: ?[]const u8) bool {
    const e = ext orelse return true;
    if (std.mem.startsWith(u8, e, ".")) return std.mem.endsWith(u8, path, e);
    if (!std.mem.endsWith(u8, path, e)) return false;
    return path.len > e.len and path[path.len - e.len - 1] == '.';
}

fn contains(haystack: []const u8, needle: []const u8, fold_case: bool) bool {
    if (!fold_case) return std.mem.indexOf(u8, haystack, needle) != null;
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn searchFile(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    needle: []const u8,
    fold_case: bool,
    max: usize,
    count: *usize,
) void {
    if (count.* >= max) return;
    const bytes = feat.readFile(arena, io, path, MAX_FILE) catch return;
    if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, 1024)], 0) != null) return; // skip binary
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var lineno: usize = 1;
    while (it.next()) |raw| : (lineno += 1) {
        if (count.* >= max) return;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (contains(line, needle, fold_case)) {
            const shown = if (line.len > MAX_LINE_OUT) line[0..MAX_LINE_OUT] else line;
            _ = feat.print(io, "{s}:{d}:{s}\n", .{ path, lineno, shown });
            count.* += 1;
        }
    }
}

fn walk(
    arena: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    needle: []const u8,
    ext: ?[]const u8,
    fold_case: bool,
    max: usize,
    count: *usize,
) void {
    if (count.* >= max) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch {
        // Not a directory — try searching as a single file.
        if (matchExt(dir_path, ext)) searchFile(arena, io, dir_path, needle, fold_case, max, count);
        return;
    };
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
                if (!shouldSkipDir(entry.name)) walk(arena, io, full, needle, ext, fold_case, max, count);
            },
            .file => {
                if (matchExt(full, ext)) searchFile(arena, io, full, needle, fold_case, max, count);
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

    var needle: ?[]const u8 = null;
    var target: []const u8 = ".";
    var ext: ?[]const u8 = null;
    var fold_case = false;
    var max: usize = DEFAULT_MAX;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-i")) {
            fold_case = true;
        } else if (std.mem.eql(u8, a, "--ext") and i + 1 < args.len) {
            i += 1;
            ext = args[i];
        } else if (std.mem.eql(u8, a, "--max") and i + 1 < args.len) {
            i += 1;
            max = std.fmt.parseInt(usize, args[i], 10) catch {
                _ = feat.err(io, "rg: invalid --max integer\n");
                return feat.EXIT_USAGE;
            };
        } else if (!std.mem.startsWith(u8, a, "-")) {
            if (needle == null) {
                needle = a;
            } else {
                target = a;
            }
        } else {
            _ = feat.err(io, "rg: usage: rg PATTERN [DIR|FILE] [--ext EXT] [-i] [--max N]\n");
            return feat.EXIT_USAGE;
        }
    }

    const pat = needle orelse {
        _ = feat.err(io, "rg: usage: rg PATTERN [DIR|FILE] [--ext EXT] [-i] [--max N]\n");
        return feat.EXIT_USAGE;
    };
    var count: usize = 0;
    walk(arena, io, target, pat, ext, fold_case, max, &count);
    return if (count > 0) feat.EXIT_OK else feat.EXIT_FAIL;
}
