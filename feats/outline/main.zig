// outline — terse line\tkind\tsig symbol index for source files.
// Saves 5-15x KV-cache tokens vs reading whole files just to locate symbols.

const std = @import("std");
const feat = @import("lib/feat.zig");

const MAX_FILE = 4 * 1024 * 1024;

fn classifyLine(raw: []const u8) ?struct { kind: []const u8, sig: []const u8 } {
    const indented = raw.len > 0 and (raw[0] == ' ' or raw[0] == '\t');
    const line = std.mem.trimStart(u8, raw, " \t");
    if (line.len == 0 or std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "/*")) {
        return null;
    }
    const rules = [_]struct { prefix: []const u8, kind: []const u8 }{
        .{ .prefix = "pub async fn ", .kind = "fn" },
        .{ .prefix = "pub(crate) fn ", .kind = "fn" },
        .{ .prefix = "pub fn ", .kind = "fn" },
        .{ .prefix = "async fn ", .kind = "fn" },
        .{ .prefix = "fn ", .kind = "fn" },
        .{ .prefix = "func ", .kind = "fn" },
        .{ .prefix = "export function ", .kind = "fn" },
        .{ .prefix = "function ", .kind = "fn" },
        .{ .prefix = "pub struct ", .kind = "struct" },
        .{ .prefix = "struct ", .kind = "struct" },
        .{ .prefix = "pub enum ", .kind = "enum" },
        .{ .prefix = "enum ", .kind = "enum" },
        .{ .prefix = "pub trait ", .kind = "trait" },
        .{ .prefix = "trait ", .kind = "trait" },
        .{ .prefix = "impl ", .kind = "impl" },
        .{ .prefix = "impl<", .kind = "impl" },
        .{ .prefix = "pub const ", .kind = "const" },
        .{ .prefix = "const ", .kind = "const" },
        .{ .prefix = "export interface ", .kind = "iface" },
        .{ .prefix = "interface ", .kind = "iface" },
        .{ .prefix = "type ", .kind = "type" },
    };
    for (rules) |r| {
        if (indented and std.mem.eql(u8, r.kind, "const")) continue;
        if (std.mem.startsWith(u8, line, r.prefix)) {
            const sig = std.mem.trimEnd(u8, line, " \t\r{");
            const capped = if (sig.len > 120) sig[0..120] else sig;
            return .{ .kind = r.kind, .sig = capped };
        }
    }
    return null;
}

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return feat.EXIT_FAIL;
    if (args.len < 2) {
        _ = feat.err(io, "outline: usage: outline <file> [file...]\n");
        return feat.EXIT_USAGE;
    }
    const multi = args.len > 2;
    for (args[1..]) |path| {
        const bytes = feat.readFile(arena, io, path, MAX_FILE) catch {
            _ = feat.eprint(io, "outline: cannot read '{s}'\n", .{path});
            return feat.EXIT_FAIL;
        };
        var it = std.mem.splitScalar(u8, bytes, '\n');
        var lineno: usize = 1;
        while (it.next()) |line| : (lineno += 1) {
            if (classifyLine(line)) |hit| {
                if (multi) {
                    _ = feat.print(io, "{s}:{d}\t{s}\t{s}\n", .{ path, lineno, hit.kind, hit.sig });
                } else {
                    _ = feat.print(io, "{d}\t{s}\t{s}\n", .{ lineno, hit.kind, hit.sig });
                }
            }
        }
    }
    return feat.EXIT_OK;
}
