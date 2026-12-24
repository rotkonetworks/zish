// fuse — deterministic post-training ensemble fusion & conflict gate.
//
// Zero Python, zero libc, finite action bank with fail-closed fallback.
//
//   fuse norm <csv>
//     1st–99th percentile clipped min-max normalization -> CSV floats
//   fuse topq <csv> [--q 0.01]
//     Mean of top-q fraction of values (at least 1 element)
//   fuse conflict <csv> --dm <float> [--dp 0 --dr 0 --tau 0.5 --ls 0.35 --lm 0.35 --lp 0.15 --lr 0.15]
//     Compute C = ls*Std(s) + lm*dm + lp*dp + lr*dr.
//     Prints "C=<val> Ds=<val> trigger=<0|1>". Exits 0 if C >= tau, 1 otherwise.
//   fuse score <action> <csv> [--weights csv] [--map-topq X] [--alpha 0.2] [--fallback mean]
//     Valid actions: mean | median | weighted | consistency.
//     Invalid action exits 2, or reverts to --fallback when provided.

const std = @import("std");
const feat = @import("lib/feat.zig");

const ScoreAction = enum {
    mean,
    median,
    weighted,
    consistency,

    fn parse(s: []const u8) ?ScoreAction {
        if (std.mem.eql(u8, s, "mean")) return .mean;
        if (std.mem.eql(u8, s, "median")) return .median;
        if (std.mem.eql(u8, s, "weighted")) return .weighted;
        if (std.mem.eql(u8, s, "consistency")) return .consistency;
        return null;
    }

    fn name(self: ScoreAction) []const u8 {
        return switch (self) {
            .mean => "mean",
            .median => "median",
            .weighted => "weighted",
            .consistency => "consistency",
        };
    }
};

fn parseCsvFloats(arena: std.mem.Allocator, raw: []const u8) ![]f64 {
    var list: std.ArrayList(f64) = .empty;
    var it = std.mem.tokenizeAny(u8, raw, ", \t\r\n");
    while (it.next()) |tok| {
        const v = try std.fmt.parseFloat(f64, tok);
        if (!std.math.isFinite(v)) return error.NonFiniteFloat;
        try list.append(arena, v);
    }
    if (list.items.len == 0) return error.EmptyInput;
    return list.toOwnedSlice(arena);
}

fn ascF64(_: void, a: f64, b: f64) bool {
    return a < b;
}

fn quantile(sorted: []const f64, p: f64) f64 {
    if (sorted.len == 1) return sorted[0];
    const pos = p * @as(f64, @floatFromInt(sorted.len - 1));
    const lo: usize = @intFromFloat(@floor(pos));
    const hi: usize = @min(lo + 1, sorted.len - 1);
    const frac = pos - @as(f64, @floatFromInt(lo));
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

fn computeMean(vals: []const f64) f64 {
    var sum: f64 = 0.0;
    for (vals) |v| sum += v;
    return sum / @as(f64, @floatFromInt(vals.len));
}

fn computeStd(vals: []const f64) f64 {
    const m = computeMean(vals);
    var acc: f64 = 0.0;
    for (vals) |v| {
        const d = v - m;
        acc += d * d;
    }
    return @sqrt(acc / @as(f64, @floatFromInt(vals.len)));
}

fn computeMedian(arena: std.mem.Allocator, vals: []const f64) !f64 {
    const buf = try arena.dupe(f64, vals);
    std.mem.sort(f64, buf, {}, ascF64);
    const mid = buf.len / 2;
    if (buf.len % 2 == 1) return buf[mid];
    return 0.5 * (buf[mid - 1] + buf[mid]);
}

fn computeTopQ(arena: std.mem.Allocator, vals: []const f64, q: f64) !f64 {
    const buf = try arena.dupe(f64, vals);
    std.mem.sort(f64, buf, {}, ascF64);
    const raw_k: usize = @intFromFloat(@ceil(@max(0.0, @min(1.0, q)) * @as(f64, @floatFromInt(buf.len))));
    const k = @max(@as(usize, 1), @min(raw_k, buf.len));
    var sum: f64 = 0.0;
    var i: usize = buf.len - k;
    while (i < buf.len) : (i += 1) sum += buf[i];
    return sum / @as(f64, @floatFromInt(k));
}

fn computeWeighted(vals: []const f64, weights: ?[]const f64) !f64 {
    const ws = weights orelse return computeMean(vals);
    if (ws.len != vals.len) return error.WeightLengthMismatch;
    var wsum: f64 = 0.0;
    for (ws) |w| {
        if (w < 0.0) return error.NegativeWeight;
        wsum += w;
    }
    if (wsum <= 0.0) return error.ZeroWeightSum;
    var acc: f64 = 0.0;
    for (vals, ws) |v, w| acc += (w / wsum) * v;
    return acc;
}

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return feat.EXIT_FAIL;

    if (args.len < 3) {
        _ = feat.err(io, "usage: fuse <norm|topq|conflict|score> ...\n");
        return feat.EXIT_USAGE;
    }

    const sub = args[1];

    if (std.mem.eql(u8, sub, "norm")) {
        const vals = parseCsvFloats(arena, args[2]) catch {
            _ = feat.err(io, "fuse norm: invalid float csv\n");
            return feat.EXIT_USAGE;
        };
        const sorted = arena.dupe(f64, vals) catch return feat.EXIT_FAIL;
        std.mem.sort(f64, sorted, {}, ascF64);
        const lo = quantile(sorted, 0.01);
        const hi = quantile(sorted, 0.99);
        const span = hi - lo;
        var out_buf: std.ArrayList(u8) = .empty;
        for (vals, 0..) |v, i| {
            const norm = if (span > 1e-12) @max(0.0, @min(1.0, (v - lo) / span)) else 0.0;
            if (i > 0) out_buf.append(arena, ',') catch return feat.EXIT_FAIL;
            const piece = std.fmt.allocPrint(arena, "{d:.6}", .{norm}) catch return feat.EXIT_FAIL;
            out_buf.appendSlice(arena, piece) catch return feat.EXIT_FAIL;
        }
        out_buf.append(arena, '\n') catch return feat.EXIT_FAIL;
        _ = feat.out(io, out_buf.items);
        return feat.EXIT_OK;
    }

    if (std.mem.eql(u8, sub, "topq")) {
        const vals = parseCsvFloats(arena, args[2]) catch {
            _ = feat.err(io, "fuse topq: invalid float csv\n");
            return feat.EXIT_USAGE;
        };
        var q: f64 = 0.01;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--q") and i + 1 < args.len) {
                i += 1;
                q = std.fmt.parseFloat(f64, args[i]) catch {
                    _ = feat.err(io, "fuse topq: invalid --q\n");
                    return feat.EXIT_USAGE;
                };
            } else {
                _ = feat.err(io, "fuse topq: unknown flag\n");
                return feat.EXIT_USAGE;
            }
        }
        const tq = computeTopQ(arena, vals, q) catch return feat.EXIT_FAIL;
        _ = feat.print(io, "{d:.6}\n", .{tq});
        return feat.EXIT_OK;
    }

    if (std.mem.eql(u8, sub, "conflict")) {
        const scores = parseCsvFloats(arena, args[2]) catch {
            _ = feat.err(io, "fuse conflict: invalid score csv\n");
            return feat.EXIT_USAGE;
        };
        var dm: f64 = 0.0;
        var dp: f64 = 0.0;
        var dr: f64 = 0.0;
        var tau: f64 = 0.5;
        var ls: f64 = 0.35;
        var lm: f64 = 0.35;
        var lp: f64 = 0.15;
        var lr: f64 = 0.15;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            const flag = args[i];
            if (i + 1 >= args.len) {
                _ = feat.err(io, "fuse conflict: missing value for flag\n");
                return feat.EXIT_USAGE;
            }
            i += 1;
            const val = std.fmt.parseFloat(f64, args[i]) catch {
                _ = feat.err(io, "fuse conflict: invalid numeric flag\n");
                return feat.EXIT_USAGE;
            };
            if (std.mem.eql(u8, flag, "--dm")) {
                dm = val;
            } else if (std.mem.eql(u8, flag, "--dp")) {
                dp = val;
            } else if (std.mem.eql(u8, flag, "--dr")) {
                dr = val;
            } else if (std.mem.eql(u8, flag, "--tau")) {
                tau = val;
            } else if (std.mem.eql(u8, flag, "--ls")) {
                ls = val;
            } else if (std.mem.eql(u8, flag, "--lm")) {
                lm = val;
            } else if (std.mem.eql(u8, flag, "--lp")) {
                lp = val;
            } else if (std.mem.eql(u8, flag, "--lr")) {
                lr = val;
            } else {
                _ = feat.err(io, "fuse conflict: unknown flag\n");
                return feat.EXIT_USAGE;
            }
        }
        const ds = computeStd(scores);
        const c = ls * ds + lm * dm + lp * dp + lr * dr;
        const trig: u8 = if (c >= tau) 1 else 0;
        _ = feat.print(io, "C={d:.6} Ds={d:.6} trigger={d}\n", .{ c, ds, trig });
        return if (trig == 1) feat.EXIT_OK else feat.EXIT_FAIL;
    }

    if (std.mem.eql(u8, sub, "score")) {
        if (args.len < 4) {
            _ = feat.err(io, "usage: fuse score <action> <csv> [--weights csv --map-topq X --alpha 0.2 --fallback mean]\n");
            return feat.EXIT_USAGE;
        }
        const action_raw = args[2];
        const scores = parseCsvFloats(arena, args[3]) catch {
            _ = feat.err(io, "fuse score: invalid score csv\n");
            return feat.EXIT_USAGE;
        };
        var weights: ?[]const f64 = null;
        var map_topq: f64 = 0.0;
        var alpha: f64 = 0.2;
        var fallback: ?ScoreAction = null;

        var i: usize = 4;
        while (i < args.len) : (i += 1) {
            const flag = args[i];
            if (i + 1 >= args.len) {
                _ = feat.err(io, "fuse score: missing value for flag\n");
                return feat.EXIT_USAGE;
            }
            i += 1;
            if (std.mem.eql(u8, flag, "--weights")) {
                weights = parseCsvFloats(arena, args[i]) catch {
                    _ = feat.err(io, "fuse score: invalid --weights\n");
                    return feat.EXIT_USAGE;
                };
            } else if (std.mem.eql(u8, flag, "--map-topq")) {
                map_topq = std.fmt.parseFloat(f64, args[i]) catch return feat.EXIT_USAGE;
            } else if (std.mem.eql(u8, flag, "--alpha")) {
                alpha = std.fmt.parseFloat(f64, args[i]) catch return feat.EXIT_USAGE;
            } else if (std.mem.eql(u8, flag, "--fallback")) {
                fallback = ScoreAction.parse(args[i]) orelse {
                    _ = feat.err(io, "fuse score: invalid --fallback action\n");
                    return feat.EXIT_USAGE;
                };
            } else {
                _ = feat.err(io, "fuse score: unknown flag\n");
                return feat.EXIT_USAGE;
            }
        }

        const action = ScoreAction.parse(action_raw) orelse blk: {
            if (fallback) |fb| {
                _ = feat.err(io, "fuse score: invalid action, reverted to fallback\n");
                break :blk fb;
            }
            _ = feat.err(io, "fuse score: invalid action (valid: mean|median|weighted|consistency)\n");
            return feat.EXIT_USAGE;
        };

        const result = switch (action) {
            .mean => computeMean(scores),
            .median => computeMedian(arena, scores) catch return feat.EXIT_FAIL,
            .weighted => computeWeighted(scores, weights) catch {
                _ = feat.err(io, "fuse score: invalid weights\n");
                return feat.EXIT_USAGE;
            },
            .consistency => blk: {
                const w = computeWeighted(scores, weights) catch {
                    _ = feat.err(io, "fuse score: invalid weights\n");
                    return feat.EXIT_USAGE;
                };
                const a = @max(0.0, @min(1.0, alpha));
                break :blk (1.0 - a) * w + a * map_topq;
            },
        };
        _ = feat.print(io, "{s}={d:.6}\n", .{ action.name(), result });
        return feat.EXIT_OK;
    }

    _ = feat.err(io, "fuse: unknown subcommand\n");
    return feat.EXIT_USAGE;
}
