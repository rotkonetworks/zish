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
