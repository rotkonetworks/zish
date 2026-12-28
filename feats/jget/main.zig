// jget - pull one value out of a JSON *document* by path.
//   jget PATH [FILE]         value on stdout: strings unquoted, numbers raw
//   jget -j PATH [FILE]      the raw JSON subtree at PATH
//   jget -q PATH [FILE]      no output, exit status is the answer
//
// PATH is dot-separated, with integer elements indexing arrays and `*`
// selecting the first object member (or index 0 of an array):
//   result.sync_info.latest_block_height
//   markets.0.ticker
//   query.pages.*.extract
//
// Why a feat: `jls` scans a scalar after `"key":` on a *line*, so it returns
// nothing for a nested object — on a real cometbft `/status` payload it silently
// prints nothing, which is how a block-height reader ends up shelling out to
// pcli every 2 s. This one walks the document properly (brace/bracket matching
// that respects string escapes), so nested paths work on real payloads.
//
// It is a reader, not a validator: it finds the path and prints exactly the
// bytes there. Malformed JSON is a miss (exit 1), not a parse error to explain.
const std = @import("std");
const feat = @import("lib/feat.zig");

const MAX_INPUT = 64 * 1024 * 1024;

/// Skip whitespace, return the index of the next significant byte.
fn skipWs(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and (s[j] == ' ' or s[j] == '\t' or s[j] == '\n' or s[j] == '\r')) j += 1;
    return j;
}

/// End index (exclusive) of the string starting at s[i] == '"'.
fn stringEnd(s: []const u8, i: usize) ?usize {
    var j = i + 1;
    while (j < s.len) {
        if (s[j] == '\\') {
            j += 2;
            continue;
        }
        if (s[j] == '"') return j + 1;
        j += 1;
    }
    return null;
}

/// End index (exclusive) of the value starting at i (object, array, string,
/// number, true/false/null), by matching brackets and respecting strings.
fn valueEnd(s: []const u8, i: usize) ?usize {
    const start = skipWs(s, i);
    if (start >= s.len) return null;
    switch (s[start]) {
        '"' => return stringEnd(s, start),
        '{', '[' => {
            const open = s[start];
            const close: u8 = if (open == '{') '}' else ']';
            var depth: usize = 0;
            var j = start;
            while (j < s.len) {
                const c = s[j];
                if (c == '"') {
                    j = stringEnd(s, j) orelse return null;
                    continue;
                }
                if (c == open) depth += 1;
                if (c == close) {
                    depth -= 1;
                    if (depth == 0) return j + 1;
                }
                j += 1;
            }
            return null;
        },
        else => {
            var j = start;
            while (j < s.len and s[j] != ',' and s[j] != '}' and s[j] != ']' and
                s[j] != ' ' and s[j] != '\t' and s[j] != '\n' and s[j] != '\r') j += 1;
            return j;
        },
    }
}

/// The value bytes for object key `key` inside the object starting at s[i] == '{'.
fn objectMember(s: []const u8, i: usize, key: []const u8) ?[]const u8 {
    var j = skipWs(s, i);
    if (j >= s.len or s[j] != '{') return null;
    j += 1;
    while (j < s.len) {
        j = skipWs(s, j);
        if (j >= s.len) return null;
        if (s[j] == '}') return null;
        if (s[j] != '"') return null;
        const ke = stringEnd(s, j) orelse return null;
        const this_key = s[j + 1 .. ke - 1];
        j = skipWs(s, ke);
        if (j >= s.len or s[j] != ':') return null;
        j = skipWs(s, j + 1);
        const ve = valueEnd(s, j) orelse return null;
        if (std.mem.eql(u8, this_key, key)) return s[j..ve];
        j = skipWs(s, ve);
        if (j < s.len and s[j] == ',') j += 1 else return null;
    }
    return null;
}

/// The first value bytes inside the object starting at s[i] == '{'.
fn firstObjectMember(s: []const u8, i: usize) ?[]const u8 {
    var j = skipWs(s, i);
    if (j >= s.len or s[j] != '{') return null;
    j = skipWs(s, j + 1);
    if (j >= s.len or s[j] == '}' or s[j] != '"') return null;
    const ke = stringEnd(s, j) orelse return null;
    j = skipWs(s, ke);
    if (j >= s.len or s[j] != ':') return null;
    j = skipWs(s, j + 1);
    const ve = valueEnd(s, j) orelse return null;
    return s[j..ve];
}

/// The element at index `n` inside the array starting at s[i] == '['.
fn arrayIndex(s: []const u8, i: usize, n: usize) ?[]const u8 {
    var j = skipWs(s, i);
    if (j >= s.len or s[j] != '[') return null;
    j += 1;
    var idx: usize = 0;
    while (j < s.len) {
        j = skipWs(s, j);
        if (j >= s.len or s[j] == ']') return null;
        const ve = valueEnd(s, j) orelse return null;
        if (idx == n) return s[j..ve];
        idx += 1;
        j = skipWs(s, ve);
        if (j < s.len and s[j] == ',') j += 1 else return null;
    }
    return null;
}

fn walk(doc: []const u8, path: []const u8) ?[]const u8 {
    var cur: []const u8 = doc;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, "*")) {
            const first = skipWs(cur, 0);
            if (first >= cur.len) return null;
            cur = switch (cur[first]) {
                '{' => firstObjectMember(cur, first) orelse return null,
                '[' => arrayIndex(cur, first, 0) orelse return null,
                else => return null,
            };
            continue;
        }
        const is_index = std.fmt.parseInt(usize, part, 10) catch null;
        if (is_index) |n| {
            cur = arrayIndex(cur, 0, n) orelse return null;
        } else {
            cur = objectMember(cur, 0, part) orelse return null;
        }
    }
    return cur;
}

/// Unescape a quoted JSON string without fixed length truncation, including
/// `\uXXXX` and UTF-16 surrogate pairs.
fn unescapeJsonString(alloc: std.mem.Allocator, v: []const u8) ![]u8 {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    errdefer o.deinit(alloc);
    var j: usize = 1;
    const end = v.len - 1;
    while (j < end) {
        if (v[j] == '\\' and j + 1 < end) {
            j += 1;
            switch (v[j]) {
                'n' => {
                    try o.append(alloc, '\n');
                    j += 1;
                },
                't' => {
                    try o.append(alloc, '\t');
                    j += 1;
                },
                'r' => {
                    try o.append(alloc, '\r');
                    j += 1;
                },
                'b' => {
                    try o.append(alloc, 0x08);
                    j += 1;
                },
                'f' => {
                    try o.append(alloc, 0x0C);
                    j += 1;
                },
                'u' => {
                    if (j + 5 <= end) {
                        const unit = std.fmt.parseInt(u16, v[j + 1 .. j + 5], 16) catch {
                            try o.append(alloc, 'u');
                            j += 1;
                            continue;
                        };
                        j += 5;
                        var cp: u21 = unit;
                        if (unit >= 0xD800 and unit <= 0xDBFF and j + 6 <= end and v[j] == '\\' and v[j + 1] == 'u') {
                            const low = std.fmt.parseInt(u16, v[j + 2 .. j + 6], 16) catch 0;
                            if (low >= 0xDC00 and low <= 0xDFFF) {
                                cp = 0x10000 + ((@as(u21, unit - 0xD800)) << 10) + @as(u21, low - 0xDC00);
                                j += 6;
                            }
                        }
                        var ub: [4]u8 = undefined;
                        const ln = std.unicode.utf8Encode(cp, &ub) catch 0;
                        if (ln > 0) try o.appendSlice(alloc, ub[0..ln]);
                    } else {
                        try o.append(alloc, 'u');
                        j += 1;
                    }
                },
                else => {
                    try o.append(alloc, v[j]);
                    j += 1;
                },
            }
        } else {
            try o.append(alloc, v[j]);
            j += 1;
        }
    }
    return o.toOwnedSlice(alloc);
}

pub fn main(init: std.process.Init) void {
    feat.restoreSigpipe();
    const alloc = init.gpa;
    const arena = init.arena.allocator();
    const argv = init.minimal.args.toSlice(arena) catch return;

    var raw = false;
    var quiet = false;
    var path: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-j")) raw = true else if (std.mem.eql(u8, a, "-q")) quiet = true else if (path == null) path = a else file = a;
    }
    const p = path orelse {
        _ = feat.err(init.io, "usage: jget [-j|-q] PATH [FILE]\n");
        std.process.exit(feat.EXIT_USAGE);
    };

    const data: []const u8 = if (file) |f|
        feat.readFile(alloc, init.io, f, MAX_INPUT) catch {
            _ = feat.eprint(init.io, "jget: cannot read {s}\n", .{f});
            std.process.exit(feat.EXIT_FAIL);
        }
    else blk: {
        if (feat.stdinIsTty(init.io)) {
            _ = feat.err(init.io, "jget: no input (stdin is a terminal)\n");
            std.process.exit(feat.EXIT_USAGE);
        }
        break :blk feat.slurpStdin(arena, init.io) catch {
            _ = feat.err(init.io, "jget: cannot read stdin\n");
            std.process.exit(feat.EXIT_FAIL);
        };
    };
    defer if (file != null) alloc.free(data);

    const v = walk(data, p) orelse std.process.exit(feat.EXIT_FAIL);
    if (quiet) return;

    if (raw) {
        _ = feat.out(init.io, v);
        _ = feat.out(init.io, "\n");
    } else if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') {
        const unescaped = unescapeJsonString(alloc, v) catch {
            _ = feat.err(init.io, "jget: out of memory\n");
            std.process.exit(feat.EXIT_FAIL);
        };
        defer alloc.free(unescaped);
        _ = feat.out(init.io, unescaped);
        _ = feat.out(init.io, "\n");
    } else {
        _ = feat.out(init.io, v);
        _ = feat.out(init.io, "\n");
    }
}

test "walk supports wildcard on objects and arrays" {
    const doc =
        \\{"query":{"pages":{"11398":{"title":"Risto Ryti","extract":"Risto Ryti \u2013 p\u00e4\u00e4ministeri"}}},"items":["first","second"]}
    ;
    const raw = walk(doc, "query.pages.*.extract").?;
    const decoded = try unescapeJsonString(std.testing.allocator, raw);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("Risto Ryti – pääministeri", decoded);

    const item = walk(doc, "items.*").?;
    try std.testing.expectEqualStrings("\"first\"", item);
}

test "unescapeJsonString handles surrogate pairs and long strings" {
    const pair = try unescapeJsonString(std.testing.allocator, "\"\\uD83D\\uDE00\"");
    defer std.testing.allocator.free(pair);
    try std.testing.expectEqualStrings("😀", pair);

    var big: std.ArrayListUnmanaged(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    try big.append(std.testing.allocator, '"');
    try big.appendNTimes(std.testing.allocator, 'a', 12_000);
    try big.append(std.testing.allocator, '"');
    const out_str = try unescapeJsonString(std.testing.allocator, big.items);
    defer std.testing.allocator.free(out_str);
    try std.testing.expectEqual(@as(usize, 12_000), out_str.len);
}
