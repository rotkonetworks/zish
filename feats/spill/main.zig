// spill — keep head+tail within --cap bytes, save full stream to a temp file,
// and emit one terse pk slice hint so no noisy command blows a local KV cache.

const std = @import("std");
const feat = @import("lib/feat.zig");

const DEFAULT_CAP: usize = 4096;

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return feat.EXIT_FAIL;

    var cap: usize = DEFAULT_CAP;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--cap") and i + 1 < args.len) {
            i += 1;
            cap = std.fmt.parseInt(usize, args[i], 10) catch {
                _ = feat.err(io, "spill: invalid --cap integer\n");
                return feat.EXIT_USAGE;
            };
            if (cap < 256) cap = 256;
        } else {
            _ = feat.err(io, "spill: usage: spill [--cap BYTES]\n");
            return feat.EXIT_USAGE;
        }
    }

    const bytes = feat.slurpStdin(arena, io) catch {
        _ = feat.err(io, "spill: failed to read stdin\n");
        return feat.EXIT_FAIL;
    };
    if (bytes.len <= cap) {
        return if (feat.out(io, bytes)) feat.EXIT_OK else feat.EXIT_FAIL;
    }

    const head = cap / 2;
    const tail = cap - head;
    const dropped = bytes.len - head - tail;
    var pbuf: [512]u8 = undefined;
    const spilled = feat.spillTemp(arena, io, &pbuf, "spill", bytes);

    _ = feat.out(io, bytes[0..head]);
    if (spilled) |path| {
        _ = feat.print(io, "\n[+{d}B -> {s}; slice: pk 120..180 {s}]\n", .{ dropped, path, path });
    } else {
        _ = feat.print(io, "\n[+{d}B dropped; spill failed]\n", .{dropped});
    }
    _ = feat.out(io, bytes[bytes.len - tail ..]);
    return feat.EXIT_OK;
}
