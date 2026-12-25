//! paramexp.zig — ${var#..}/${var%..}/${var/a/b} parameter-expansion string
//! ops, extracted from Shell.zig. Pure functions (allocator passed in); the
//! only dependency is glob matching.
const std = @import("std");
const glob = @import("glob.zig");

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

    // For greedy, try matching from longest to shortest
    // For non-greedy, try matching from shortest to longest
    if (greedy) {
        var match_len = str.len;
        while (match_len > 0) : (match_len -= 1) {
            if (glob.matchGlob(pattern, str[0..match_len])) {
                return str[match_len..];
            }
        }
    } else {
        var match_len: usize = 1;
        while (match_len <= str.len) : (match_len += 1) {
            if (glob.matchGlob(pattern, str[0..match_len])) {
                return str[match_len..];
            }
        }
    }
    return str;
}

/// Strip suffix from string using glob pattern matching
/// If greedy is true, removes longest match; otherwise removes shortest match
pub fn stripSuffix(str: []const u8, pattern: []const u8, greedy: bool) []const u8 {
    if (str.len == 0 or pattern.len == 0) return str;

    // For greedy, try matching from longest to shortest
    // For non-greedy, try matching from shortest to longest
    if (greedy) {
        var match_start: usize = 0;
        while (match_start < str.len) : (match_start += 1) {
            if (glob.matchGlob(pattern, str[match_start..])) {
                return str[0..match_start];
            }
        }
    } else {
        var match_start = str.len;
        while (match_start > 0) : (match_start -= 1) {
            if (glob.matchGlob(pattern, str[match_start - 1 ..])) {
                return str[0 .. match_start - 1];
            }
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
        // Try to match pattern at this position
        var matched = false;
        if (!replaced or replace_all) {
            // Try each possible match length at this position
            var match_len = str.len - i;
            while (match_len > 0) : (match_len -= 1) {
                if (glob.matchGlob(pattern, str[i .. i + match_len])) {
                    try result.appendSlice(allocator, replacement);
                    i += match_len;
                    matched = true;
                    replaced = true;
                    break;
                }
            }
        }

        if (!matched) {
            try result.append(allocator, str[i]);
            i += 1;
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
        // Longest match anchored at start.
        var match_len = str.len;
        while (true) : (match_len -= 1) {
            if (glob.matchGlob(pattern, str[0..match_len])) {
                try result.appendSlice(allocator, replacement);
                try result.appendSlice(allocator, str[match_len..]);
                return result.toOwnedSlice(allocator);
            }
            if (match_len == 0) break;
        }
    } else { // '%' - longest match anchored at end
        var start: usize = 0;
        while (start <= str.len) : (start += 1) {
            if (glob.matchGlob(pattern, str[start..])) {
                try result.appendSlice(allocator, str[0..start]);
                try result.appendSlice(allocator, replacement);
                return result.toOwnedSlice(allocator);
            }
        }
    }
    return allocator.dupe(u8, str);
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
