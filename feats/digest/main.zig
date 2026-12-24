// digest — immutable content-addressed artifact store for `bus --ref`.
//
//   digest put [file|-]    hash bytes with SHA-256, store via O_EXCL, print hex
//   digest get <sha256>    read blob, verify SHA-256 matches, write to stdout
//   digest has <sha256>    exit 0 if blob exists, 1 otherwise

const std = @import("std");
const feat = @import("lib/feat.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const MAX_BLOB = 16 * 1024 * 1024;

fn blobRoot(arena: std.mem.Allocator, io: std.Io) ?[]const u8 {
    if (feat.env(arena, io, "ZISH_BUS")) |p| {
        if (p.len > 0) return std.fmt.allocPrint(arena, "{s}/blobs", .{p}) catch null;
    }
    const home = feat.env(arena, io, "HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.allocPrint(arena, "{s}/.zish/bus/blobs", .{home}) catch null;
}

fn validHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        }
    }
    return true;
}

fn sha256Hex(bytes: []const u8, out: *[64]u8) void {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const hex = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
}

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return feat.EXIT_FAIL;
    if (args.len < 2) {
        _ = feat.err(io, "digest: usage: digest put [file|-] | get <sha256> | has <sha256>\n");
        return feat.EXIT_USAGE;
    }
    const root = blobRoot(arena, io) orelse {
        _ = feat.err(io, "digest: no HOME (set ZISH_BUS)\n");
        return feat.EXIT_FAIL;
    };
    const sub = args[1];

    if (std.mem.eql(u8, sub, "put")) {
        const bytes = if (args.len >= 3 and !std.mem.eql(u8, args[2], "-"))
            feat.readFile(arena, io, args[2], MAX_BLOB) catch {
                _ = feat.eprint(io, "digest: cannot read '{s}'\n", .{args[2]});
                return feat.EXIT_FAIL;
            }
        else
            feat.slurpStdin(arena, io) catch {
                _ = feat.err(io, "digest: cannot read stdin\n");
                return feat.EXIT_FAIL;
            };
        if (bytes.len > MAX_BLOB) {
            _ = feat.eprint(io, "digest: blob too large ({d} > {d})\n", .{ bytes.len, MAX_BLOB });
            return feat.EXIT_FAIL;
        }
        var hex: [64]u8 = undefined;
        sha256Hex(bytes, &hex);
        std.Io.Dir.cwd().createDirPath(io, root) catch {
            _ = feat.err(io, "digest: cannot create blob dir\n");
            return feat.EXIT_FAIL;
        };
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ root, hex[0..] }) catch return feat.EXIT_FAIL;
        feat.publish(io, path, bytes) catch |e| switch (e) {
            error.PathAlreadyExists => {}, // idempotent content-addressed write
            else => {
                _ = feat.err(io, "digest: write failed\n");
                return feat.EXIT_FAIL;
            },
        };
        _ = feat.print(io, "{s}\n", .{hex[0..]});
        return feat.EXIT_OK;
    }

    if (std.mem.eql(u8, sub, "get") or std.mem.eql(u8, sub, "has")) {
        if (args.len < 3 or !validHex64(args[2])) {
            _ = feat.err(io, "digest: expected 64-char lowercase sha256 hex\n");
            return feat.EXIT_USAGE;
        }
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ root, args[2] }) catch return feat.EXIT_FAIL;
        const bytes = feat.readFile(arena, io, path, MAX_BLOB) catch return feat.EXIT_FAIL;
        var actual: [64]u8 = undefined;
        sha256Hex(bytes, &actual);
        if (!std.mem.eql(u8, actual[0..], args[2])) {
            _ = feat.err(io, "digest: hash mismatch (corrupted blob)\n");
            return feat.EXIT_FAIL;
        }
        if (std.mem.eql(u8, sub, "get")) {
            if (!feat.out(io, bytes)) return feat.EXIT_FAIL;
        }
        return feat.EXIT_OK;
    }

    _ = feat.eprint(io, "digest: unknown subcommand '{s}'\n", .{sub});
    return feat.EXIT_USAGE;
}
