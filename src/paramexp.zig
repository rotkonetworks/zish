//! paramexp.zig — ${var#..}/${var%..}/${var/a/b} parameter-expansion string
//! ops, extracted from Shell.zig. Pure functions (allocator passed in); the
//! only dependency is glob matching.
const std = @import("std");
const glob = @import("glob.zig");
const unicode_case = @import("unicode_case.zig");

pub fn isSubstringOffset(rest: []const u8) bool {
    if (rest.len == 0) return false;
    const c = rest[0];
    if (std.ascii.isDigit(c)) return true;
    if (c == '(') return true;
    if (c == ' ' or c == '\t') return true;
    return false;
}

/// Parse a substring offset/length expression starting at input[i.*], advancing i.
/// Handles an optional '(' ... ')' arithmetic wrapper and a leading sign.
pub fn parseOffsetExpr(input: []const u8, i: *usize) i64 {
    var paren = false;
    if (i.* < input.len and input[i.*] == '(') {
        paren = true;
        i.* += 1;
        while (i.* < input.len and (input[i.*] == ' ' or input[i.*] == '\t')) i.* += 1;
    }
    const start = i.*;
    if (i.* < input.len and (input[i.*] == '-' or input[i.*] == '+')) i.* += 1;
    while (i.* < input.len and std.ascii.isDigit(input[i.*])) i.* += 1;
    const num_str = input[start..i.*];
    const val = std.fmt.parseInt(i64, num_str, 10) catch 0;
    if (paren) {
        while (i.* < input.len and input[i.*] != ')') i.* += 1;
        if (i.* < input.len and input[i.*] == ')') i.* += 1;
    }
    return val;
}

pub fn stripPrefix(str: []const u8, pattern: []const u8, greedy: bool) []const u8 {
    if (str.len == 0 or pattern.len == 0) return str;

    // For greedy, try matching from longest to shortest on UTF-8 boundaries.
    // For non-greedy, check 0-length first (so `${x#*}` returns `x`), then step up.
    if (greedy) {
        var match_len = str.len;
        while (true) {
            if (glob.matchGlob(pattern, str[0..match_len])) {
                return str[match_len..];
            }
            if (match_len == 0) break;
            match_len = glob.prevUtf8Boundary(str, match_len);
        }
    } else {
        var match_len: usize = 0;
        while (true) {
            if (glob.matchGlob(pattern, str[0..match_len])) {
                return str[match_len..];
            }
            if (match_len >= str.len) break;
            match_len += glob.decodeUtf8At(str, match_len).len;
        }
    }
    return str;
}

/// Strip suffix from string using glob pattern matching
/// If greedy is true, removes longest match; otherwise removes shortest match
pub fn stripSuffix(str: []const u8, pattern: []const u8, greedy: bool) []const u8 {
    if (str.len == 0 or pattern.len == 0) return str;

    // For greedy, try matching from longest to shortest on UTF-8 boundaries.
    // For non-greedy, check 0-length first (so `${x%*}` returns `x`), then step down.
    if (greedy) {
        var match_start: usize = 0;
        while (true) {
            if (glob.matchGlob(pattern, str[match_start..])) {
                return str[0..match_start];
            }
            if (match_start >= str.len) break;
            match_start += glob.decodeUtf8At(str, match_start).len;
        }
    } else {
        var match_start = str.len;
        while (true) {
            if (glob.matchGlob(pattern, str[match_start..])) {
                return str[0..match_start];
            }
            if (match_start == 0) break;
            match_start = glob.prevUtf8Boundary(str, match_start);
        }
    }
    return str;
}

/// Replace pattern in string with replacement
/// If replace_all is true, replaces all occurrences; otherwise only first
pub fn patternReplace(allocator: std.mem.Allocator, str: []const u8, pattern: []const u8, replacement: []const u8, replace_all: bool) ![]const u8 {
    if (str.len == 0 or pattern.len == 0) return try allocator.dupe(u8, str);

    var result: std.ArrayListUnmanaged(u8) = .empty;
    defer result.deinit(allocator);

    var i: usize = 0;
    var replaced = false;

    while (i < str.len) {
        // Try to match pattern at this UTF-8 boundary.
        var matched = false;
        if (!replaced or replace_all) {
            var match_end = str.len;
            while (match_end > i) {
                if (glob.matchGlob(pattern, str[i..match_end])) {
                    try result.appendSlice(allocator, replacement);
                    i = match_end;
                    matched = true;
                    replaced = true;
                    break;
                }
                match_end = glob.prevUtf8Boundary(str, match_end);
            }
        }

        if (!matched) {
            const ch = glob.decodeUtf8At(str, i);
            try result.appendSlice(allocator, str[i .. i + ch.len]);
            i += ch.len;
        }
    }

    return try result.toOwnedSlice(allocator);
}

/// Pattern substitution with optional anchoring.
/// anchor: 0 = unanchored (delegates to patternReplace), '#' = match only at
/// the start of the string, '%' = match only at the end.
pub fn patternReplaceAnchored(allocator: std.mem.Allocator, str: []const u8, pattern: []const u8, replacement: []const u8, replace_all: bool, anchor: u8) ![]const u8 {
    if (anchor == 0) return patternReplace(allocator, str, pattern, replacement, replace_all);
    if (pattern.len == 0) return allocator.dupe(u8, str);

    var result: std.ArrayListUnmanaged(u8) = .empty;
    defer result.deinit(allocator);

    if (anchor == '#') {
        // Longest match anchored at start (on UTF-8 boundaries).
        var match_len = str.len;
        while (true) {
            if (glob.matchGlob(pattern, str[0..match_len])) {
                try result.appendSlice(allocator, replacement);
                try result.appendSlice(allocator, str[match_len..]);
                return result.toOwnedSlice(allocator);
            }
            if (match_len == 0) break;
            match_len = glob.prevUtf8Boundary(str, match_len);
        }
    } else { // '%' - longest match anchored at end (on UTF-8 boundaries).
        var start: usize = 0;
        while (true) {
            if (glob.matchGlob(pattern, str[start..])) {
                try result.appendSlice(allocator, str[0..start]);
                try result.appendSlice(allocator, replacement);
                return result.toOwnedSlice(allocator);
            }
            if (start >= str.len) break;
            start += glob.decodeUtf8At(str, start).len;
        }
    }
    return allocator.dupe(u8, str);
}

/// Modify case of the first UTF-8 character (`all == false`) or all UTF-8
/// characters (`all == true`) in `str`, optionally restricted to characters
/// matching `pattern` (bash `${var^pat}`, `${var^^pat}`, `${var,pat}`, `${var,,pat}`).
pub fn modifyCase(allocator: std.mem.Allocator, str: []const u8, upper: bool, all: bool, pattern: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, str.len);

    var i: usize = 0;
    var enc_buf: [4]u8 = undefined;
    while (i < str.len) {
        const ch = glob.decodeUtf8At(str, i);
        const raw = str[i .. i + ch.len];
        const should_check = all or i == 0;
        if (should_check and ch.valid and (pattern.len == 0 or glob.matchGlob(pattern, raw))) {
            const mapped = if (upper) unicode_case.toUpper(ch.cp) else unicode_case.toLower(ch.cp);
            if (mapped == ch.cp) {
                try out.appendSlice(allocator, raw);
            } else {
                const n = std.unicode.utf8Encode(mapped, &enc_buf) catch {
                    try out.appendSlice(allocator, raw);
                    i += ch.len;
                    continue;
                };
                try out.appendSlice(allocator, enc_buf[0..n]);
            }
        } else {
            try out.appendSlice(allocator, raw);
        }
        i += ch.len;
    }

    return out.toOwnedSlice(allocator);
}

/// Length in bytes of the UTF-8 character starting at `s[pos]`.
/// Valid RFC 3629 sequences return 1..4; invalid, truncated, overlong,
/// surrogate, or >U+10FFFF lead bytes return 1 (strict RFC 3629; note bash
/// still decodes 4-byte >U+10FFFF sequences as a single character).
pub fn utf8CharLenAt(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return 0;
    if (s[pos] < 0x80) return 1;
    const len = std.unicode.utf8ByteSequenceLength(s[pos]) catch return 1;
    if (pos + len > s.len) return 1;
    _ = std.unicode.utf8Decode(s[pos .. pos + len]) catch return 1;
    return len;
}

/// Count UTF-8 characters in `s` (invalid bytes count as 1 each).
pub fn utf8CharCount(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (count += 1) {
        i += utf8CharLenAt(s, i);
    }
    return count;
}

/// Byte offset of the `char_index`-th UTF-8 character in `s`, clamped to `s.len`.
pub fn utf8ByteOffset(s: []const u8, char_index: usize) usize {
    var i: usize = 0;
    var c: usize = 0;
    while (i < s.len and c < char_index) : (c += 1) {
        i += utf8CharLenAt(s, i);
    }
    return i;
}

/// Slice `s` by UTF-8 character offset and optional length (bash `${var:off:len}`
/// semantics). Negative offset past start yields ""; `@abs` avoids minInt(i64)
/// overflow.
pub fn utf8Slice(s: []const u8, offset: i64, length: ?i64) []const u8 {
    if (offset >= 0 and (length == null or length.? >= 0)) {
        const start_chars = std.math.cast(usize, offset) orelse return "";
        const start_byte = utf8ByteOffset(s, start_chars);
        if (length) |l| {
            const take_chars = std.math.cast(usize, l) orelse return s[start_byte..];
            const end_byte = start_byte + utf8ByteOffset(s[start_byte..], take_chars);
            return s[start_byte..end_byte];
        }
        return s[start_byte..];
    }

    const total = utf8CharCount(s);
    const start_chars: usize = if (offset < 0) blk: {
        const abs_off = @abs(offset);
        if (abs_off > total) return "";
        break :blk total - @as(usize, @intCast(abs_off));
    } else @min(std.math.cast(usize, offset) orelse total, total);

    const end_chars: usize = if (length) |l| blk: {
        if (l < 0) {
            const from_end = @abs(l);
            break :blk if (from_end >= total) start_chars else @max(start_chars, total - @as(usize, @intCast(from_end)));
        }
        break :blk @min(start_chars +| (std.math.cast(usize, l) orelse total), total);
    } else total;

    const start_byte = utf8ByteOffset(s, start_chars);
    const end_byte = start_byte + utf8ByteOffset(s[start_byte..], end_chars - start_chars);
    return s[start_byte..end_byte];
}

test "utf8CharCount handles ASCII, multibyte, combining marks, and invalid bytes" {
    try std.testing.expectEqual(@as(usize, 0), utf8CharCount(""));
    try std.testing.expectEqual(@as(usize, 5), utf8CharCount("hello"));
    try std.testing.expectEqual(@as(usize, 3), utf8CharCount("กขค"));
    try std.testing.expectEqual(@as(usize, 4), utf8CharCount("aก🦀b"));
    try std.testing.expectEqual(@as(usize, 3), utf8CharCount("กี้"));
    try std.testing.expectEqual(@as(usize, 2), utf8CharCount("\xffa"));
    try std.testing.expectEqual(@as(usize, 3), utf8CharCount("\xe0\xb8a"));
    try std.testing.expectEqual(@as(usize, 2), utf8CharCount("\xc0\x80"));
    try std.testing.expectEqual(@as(usize, 3), utf8CharCount("\xed\xa0\x80"));
}

test "utf8Slice handles positive, negative, bounds, minInt, and invalid UTF-8" {
    const s = "aกข🦀z";
    try std.testing.expectEqualStrings("aก", utf8Slice(s, 0, 2));
    try std.testing.expectEqualStrings("กข", utf8Slice(s, 1, 2));
    try std.testing.expectEqualStrings("ข🦀", utf8Slice(s, 2, 2));
    try std.testing.expectEqualStrings("🦀z", utf8Slice(s, 3, 2));
    try std.testing.expectEqualStrings("z", utf8Slice(s, 4, 5));
    try std.testing.expectEqualStrings("", utf8Slice(s, 10, 2));
    try std.testing.expectEqualStrings("ข🦀z", utf8Slice(s, 2, null));
    try std.testing.expectEqualStrings("🦀z", utf8Slice(s, -2, null));
    try std.testing.expectEqualStrings("ข🦀", utf8Slice(s, -3, 2));
    try std.testing.expectEqualStrings("กข🦀", utf8Slice(s, 1, -1));
    try std.testing.expectEqualStrings("กข🦀", utf8Slice(s, -4, -1));
    try std.testing.expectEqualStrings("aกข", utf8Slice(s, -5, 3));
    try std.testing.expectEqualStrings("", utf8Slice(s, -99, null));
    try std.testing.expectEqualStrings("", utf8Slice(s, -99, 2));
    try std.testing.expectEqualStrings("", utf8Slice(s, 2, -3));
    try std.testing.expectEqualStrings("", utf8Slice(s, 0, 0));
    try std.testing.expectEqualStrings("", utf8Slice(s, std.math.minInt(i64), null));
    try std.testing.expectEqualStrings("", utf8Slice(s, 0, std.math.minInt(i64)));

    const bad = "\xffกข";
    try std.testing.expectEqualSlices(u8, "ก", utf8Slice(bad, 1, 1));
    try std.testing.expectEqualSlices(u8, "\xffก", utf8Slice(bad, 0, 2));
}

test "stripPrefix, stripSuffix, and patternReplace respect UTF-8 boundaries" {
    try std.testing.expectEqualStrings("ขค", stripPrefix("กขค", "?", false));
    try std.testing.expectEqualStrings("กขค", stripPrefix("กขค", "*", false));
    try std.testing.expectEqualStrings("", stripPrefix("กขค", "*", true));
    try std.testing.expectEqualStrings("ขค", stripPrefix("กขค", "[กข]", false));
    try std.testing.expectEqualStrings("กข", stripSuffix("กขค", "?", false));
    try std.testing.expectEqualStrings("กขค", stripSuffix("กขค", "*", false));
    try std.testing.expectEqualStrings("", stripSuffix("กขค", "*", true));
    try std.testing.expectEqualStrings("กข", stripSuffix("กขค", "[ขค]", false));

    const r1 = try patternReplace(std.testing.allocator, "กขค", "?", "X", false);
    defer std.testing.allocator.free(r1);
    try std.testing.expectEqualStrings("Xขค", r1);

    const r2 = try patternReplace(std.testing.allocator, "aก🦀b", "?", "X", true);
    defer std.testing.allocator.free(r2);
    try std.testing.expectEqualStrings("XXXX", r2);

    const r3 = try patternReplaceAnchored(std.testing.allocator, "กขค", "?", "X", false, '#');
    defer std.testing.allocator.free(r3);
    try std.testing.expectEqualStrings("Xขค", r3);

    const r4 = try patternReplaceAnchored(std.testing.allocator, "กขค", "?", "X", false, '%');
    defer std.testing.allocator.free(r4);
    try std.testing.expectEqualStrings("กขX", r4);
}

test "modifyCase handles Unicode, single/all, patterns, and invalid UTF-8" {
    const a = std.testing.allocator;
    const cases = [_]struct {
        s: []const u8,
        upper: bool,
        all: bool,
        pat: []const u8,
        want: []const u8,
    }{
        .{ .s = "école", .upper = true, .all = false, .pat = "", .want = "École" },
        .{ .s = "école", .upper = true, .all = true, .pat = "", .want = "ÉCOLE" },
        .{ .s = "ÉCOLE", .upper = false, .all = false, .pat = "", .want = "éCOLE" },
        .{ .s = "ÉCOLE", .upper = false, .all = true, .pat = "", .want = "école" },
        .{ .s = "αλφα βητα", .upper = true, .all = true, .pat = "", .want = "ΑΛΦΑ ΒΗΤΑ" },
        .{ .s = "ΑΛΦΑ", .upper = false, .all = true, .pat = "", .want = "αλφα" },
        .{ .s = "привет", .upper = true, .all = false, .pat = "", .want = "Привет" },
        .{ .s = "привет", .upper = true, .all = true, .pat = "", .want = "ПРИВЕТ" },
        .{ .s = "hello world", .upper = true, .all = true, .pat = "[aeiou]", .want = "hEllO wOrld" },
        .{ .s = "hello", .upper = true, .all = false, .pat = "[h]", .want = "Hello" },
        .{ .s = "hello", .upper = true, .all = false, .pat = "[b]", .want = "hello" },
        .{ .s = "école", .upper = true, .all = true, .pat = "[é]", .want = "École" },
        .{ .s = "\xffabc", .upper = true, .all = false, .pat = "", .want = "\xffabc" },
        .{ .s = "\xffabc", .upper = true, .all = true, .pat = "", .want = "\xffABC" },
    };
    for (cases) |tc| {
        const got = try modifyCase(a, tc.s, tc.upper, tc.all, tc.pat);
        defer a.free(got);
        try std.testing.expectEqualSlices(u8, tc.want, got);
    }
}
