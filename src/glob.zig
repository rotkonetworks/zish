// glob.zig - wildcard pattern matching and expansion

const std = @import("std");
const compat = @import("compat.zig");
const unicode_case = @import("unicode_case.zig");

pub fn expandGlob(allocator: std.mem.Allocator, pattern: []const u8) ![][]const u8 {
    // check if pattern contains glob characters
    if (!hasActiveGlobChars(pattern)) {
        // no (unescaped) glob chars, return as-is
        const result = try allocator.alloc([]const u8, 1);
        result[0] = try allocator.dupe(u8, pattern);
        return result;
    }

    // handle different glob types
    if (hasActiveDoubleStar(pattern)) {
        return expandRecursiveGlob(allocator, pattern);
    } else {
        return expandSimpleGlob(allocator, pattern);
    }
}

// Glob character check using lookup table
const glob_char_table: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    table['*'] = true;
    table['?'] = true;
    table['['] = true;
    break :blk table;
};

pub inline fn hasGlobChars(pattern: []const u8) bool {
    for (pattern) |c| {
        if (glob_char_table[c]) return true;
    }
    return false;
}

/// Like hasGlobChars, but a backslash-escaped glob character is literal.
/// Patterns built from quoted text (eval.zig FieldBuilder) escape their quoted
/// glob characters this way.
fn hasActiveGlobChars(pattern: []const u8) bool {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
        } else if (glob_char_table[pattern[i]]) return true;
    }
    return false;
}

/// An unescaped `**` (`x\**` is a literal star followed by `*`).
fn hasActiveDoubleStar(pattern: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
        } else if (pattern[i] == '*' and pattern[i + 1] == '*') return true;
    }
    return false;
}

/// Remove pattern escapes from a component that has no active glob chars.
fn unescape(allocator: std.mem.Allocator, comp: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, comp.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < comp.len) : (i += 1) {
        if (comp[i] == '\\' and i + 1 < comp.len) i += 1;
        out[n] = comp[i];
        n += 1;
    }
    return allocator.realloc(out, n);
}

fn joinPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    if (prefix.len == 0 or prefix[prefix.len - 1] == '/')
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, name });
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

fn isDirPath(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(compat.io(), path, .{}) catch return false;
    return st.kind == .directory;
}

fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

// Expands one path component at a time. Splitting at the last '/' and opening
// the directory half literally can't do `*/main.zig`: there is no directory
// called `*`, so the pattern silently came back unexpanded.
fn expandSimpleGlob(allocator: std.mem.Allocator, pattern: []const u8) ![][]const u8 {
    // leading slashes are kept verbatim (`//x` stays `//x`, as in bash)
    var lead: usize = 0;
    while (lead < pattern.len and pattern[lead] == '/') lead += 1;

    // candidate prefixes so far; "" joins as "name", "/" joins as "/name"
    var prefixes = try std.ArrayList([]const u8).initCapacity(allocator, 8);
    errdefer freeList(allocator, &prefixes);
    try prefixes.append(allocator, try allocator.dupe(u8, pattern[0..lead]));

    var it = std.mem.splitScalar(u8, pattern[lead..], '/');
    while (it.next()) |comp| {
        const is_last = it.peek() == null;
        if (comp.len == 0 and !is_last) continue; // `a//b` is `a/b`

        var next = try std.ArrayList([]const u8).initCapacity(allocator, 16);
        errdefer freeList(allocator, &next);

        for (prefixes.items) |prefix| {
            if (comp.len == 0) {
                // trailing slash: directories only, keep the slash
                if (isDirPath(prefix)) try next.append(allocator, try joinPath(allocator, prefix, ""));
            } else if (!hasActiveGlobChars(comp)) {
                const lit = try unescape(allocator, comp);
                defer allocator.free(lit);
                const joined = try joinPath(allocator, prefix, lit);
                std.Io.Dir.cwd().access(compat.io(), joined, .{}) catch {
                    allocator.free(joined);
                    continue;
                };
                try next.append(allocator, joined);
            } else {
                const dir_path = if (prefix.len == 0) "." else prefix;
                var dir = std.Io.Dir.cwd().openDir(compat.io(), dir_path, .{ .iterate = true }) catch continue;
                defer dir.close(compat.io());

                // A leading '.' is only matched by a literal '.' in the pattern
                // (POSIX: hidden files hidden from wildcards).
                const matches_dot = comp[0] == '.';
                var iter = dir.iterate();
                while (try iter.next(compat.io())) |entry| {
                    if (entry.name.len > 0 and entry.name[0] == '.' and !matches_dot) continue;
                    if (!matchGlob(comp, entry.name)) continue;
                    // an intermediate component has to be enterable
                    if (!is_last and entry.kind != .directory and entry.kind != .sym_link) continue;
                    try next.append(allocator, try joinPath(allocator, prefix, entry.name));
                }
            }
        }

        freeList(allocator, &prefixes);
        prefixes = next;
    }

    std.mem.sort([]const u8, prefixes.items, {}, stringLessThan);
    return try prefixes.toOwnedSlice(allocator);
}

fn expandRecursiveGlob(allocator: std.mem.Allocator, pattern: []const u8) ![][]const u8 {
    var results = try std.ArrayList([]const u8).initCapacity(allocator, 16);
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }

    // split on **
    const star_star_idx = std.mem.indexOf(u8, pattern, "**") orelse return error.InvalidPattern;
    const prefix = pattern[0..star_star_idx];
    // `**/x`: the suffix is a filename, so it must not keep the '/'
    const suffix = std.mem.trimStart(u8, pattern[star_star_idx + 2 ..], "/");

    // start directory
    const start_dir = if (prefix.len > 0 and prefix[prefix.len - 1] == '/')
        prefix[0 .. prefix.len - 1]
    else if (prefix.len > 0)
        prefix
    else
        ".";

    // recursively walk directories (start at depth 0)
    try walkRecursive(allocator, &results, start_dir, suffix, 0);

    // sort results
    std.mem.sort([]const u8, results.items, {}, stringLessThan);

    return try results.toOwnedSlice(allocator);
}

const MAX_GLOB_DEPTH: u8 = 32; // prevent runaway recursion

fn walkRecursive(
    allocator: std.mem.Allocator,
    results: *std.ArrayList([]const u8),
    dir_path: []const u8,
    file_pattern: []const u8,
    depth: u8,
) !void {
    // depth limit to prevent stack overflow on deep/cyclic trees
    if (depth >= MAX_GLOB_DEPTH) return;

    var dir = std.Io.Dir.cwd().openDir(compat.io(), dir_path, .{ .iterate = true }) catch return;
    defer dir.close(compat.io());

    var iter = dir.iterate();
    while (try iter.next(compat.io())) |entry| {
        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
        defer allocator.free(full_path);

        // skip hidden files unless explicitly in pattern
        // (length-guarded like the same check in expandGlob — indexing [0] on an
        // empty name is an out-of-bounds read)
        if (entry.name.len > 0 and entry.name[0] == '.' and file_pattern.len > 0 and file_pattern[0] != '.') {
            continue;
        }

        // only recurse into real directories, skip symlinks to avoid loops
        if (entry.kind == .directory) {
            try walkRecursive(allocator, results, full_path, file_pattern, depth + 1);
        }

        // check if file matches pattern
        if (file_pattern.len == 0 or matchGlob(file_pattern, entry.name)) {
            const result = try allocator.dupe(u8, full_path);
            try results.append(allocator, result);
        }
    }
}

/// A decoded UTF-8 character or a single invalid raw byte (`valid == false`).
/// Keeping `valid` prevents an invalid byte like 0xE0 from falsely matching
/// Latin-1 U+00E0 ('à').
pub const Utf8Char = struct {
    cp: u21,
    len: usize,
    valid: bool,
};

pub inline fn decodeUtf8At(s: []const u8, pos: usize) Utf8Char {
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1, .valid = true };
    const len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = b0, .len = 1, .valid = false };
    if (pos + len > s.len) return .{ .cp = b0, .len = 1, .valid = false };
    const cp = std.unicode.utf8Decode(s[pos .. pos + len]) catch return .{ .cp = b0, .len = 1, .valid = false };
    return .{ .cp = cp, .len = len, .valid = true };
}

/// Step backward one UTF-8 character (or one invalid byte) from `pos` in O(1).
pub fn prevUtf8Boundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    if (s[pos - 1] < 0x80) return pos - 1;
    var back: usize = 2;
    while (back <= 4 and back <= pos) : (back += 1) {
        const start = pos - back;
        const ch = decodeUtf8At(s, start);
        if (ch.valid and ch.len == back) return start;
    }
    return pos - 1;
}

/// Find the closing `]` for a bracket expression starting at `pattern[open_idx]`,
/// skipping nested POSIX bracket elements (`[:...:]`, `[. ... .]`, `[= ... =]`).
/// Supports leading `^` (and `!` when `allow_bang` is true) and leading literal `]`.
pub fn findBracketEnd(pattern: []const u8, open_idx: usize, allow_bang: bool) ?usize {
    if (open_idx >= pattern.len or pattern[open_idx] != '[') return null;
    var j = open_idx + 1;
    if (j < pattern.len and (pattern[j] == '^' or (allow_bang and pattern[j] == '!'))) j += 1;
    if (j < pattern.len and pattern[j] == ']') j += 1;
    while (j < pattern.len) {
        if (pattern[j] == ']') return j;
        if (pattern[j] == '[' and j + 1 < pattern.len and
            (pattern[j + 1] == ':' or pattern[j + 1] == '.' or pattern[j + 1] == '='))
        {
            const delim = [2]u8{ pattern[j + 1], ']' };
            if (std.mem.indexOfPos(u8, pattern, j + 2, &delim)) |k| {
                j = k + 2;
                continue;
            }
        }
        j += decodeUtf8At(pattern, j).len;
    }
    return null;
}

/// Match a decoded UTF-8 character against the body of `[...]` (after any
/// leading `!`/`^` and before the closing `]`). Shared by glob and `=~` regex.
pub fn matchBracketBody(body: []const u8, negated: bool, ch: Utf8Char) bool {
    var i: usize = 0;
    var matched = false;
    while (i < body.len) {
        if (body[i] == '[' and i + 1 < body.len and body[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, body, i + 2, ":]")) |close| {
                if (ch.valid and unicode_case.matchPosixClass(body[i + 2 .. close], ch.cp)) {
                    matched = true;
                    break;
                }
                i = close + 2;
                continue;
            }
        }
        const c1 = decodeUtf8At(body, i);
        const next_i = i + c1.len;
        const next_is_posix = next_i + 2 < body.len and body[next_i + 1] == '[' and body[next_i + 2] == ':';
        if (next_i < body.len and body[next_i] == '-' and next_i + 1 < body.len and !next_is_posix) {
            const c2 = decodeUtf8At(body, next_i + 1);
            if (ch.valid and c1.valid and c2.valid and ch.cp >= c1.cp and ch.cp <= c2.cp) {
                matched = true;
                break;
            }
            i = next_i + 1 + c2.len;
        } else {
            if (ch.valid == c1.valid and ch.cp == c1.cp) {
                matched = true;
                break;
            }
            i = next_i;
        }
    }
    return if (negated) !matched else matched;
}

pub fn isIfsChar(ifs: []const u8, ch: Utf8Char) bool {
    if (ch.valid and ch.cp < 0x80) {
        return std.mem.indexOfScalar(u8, ifs, @intCast(ch.cp)) != null;
    }
    var i: usize = 0;
    while (i < ifs.len) {
        const d = decodeUtf8At(ifs, i);
        if (d.valid == ch.valid and d.cp == ch.cp) return true;
        i += d.len;
    }
    return false;
}

pub inline fn isIfsWhitespace(ifs: []const u8, ch: Utf8Char) bool {
    return ch.valid and
        (ch.cp == ' ' or ch.cp == '\t' or ch.cp == '\n' or ch.cp == '\r' or ch.cp == 0x0b or ch.cp == 0x0c) and
        std.mem.indexOfScalar(u8, ifs, @intCast(ch.cp)) != null;
}

/// POSIX / UTF-8-aware `$IFS` field splitter: IFS whitespace runs collapse and
/// trim at ends; each non-whitespace IFS character separates exactly one field
/// (so consecutive non-whitespace delimiters yield empty fields).
pub const IfsSplitter = struct {
    s: []const u8,
    ifs: []const u8,
    pos: usize = 0,
    done: bool = false,

    pub fn init(s: []const u8, ifs: []const u8) IfsSplitter {
        return .{ .s = s, .ifs = ifs };
    }

    fn skipWs(self: *IfsSplitter) void {
        while (self.pos < self.s.len) {
            const ch = decodeUtf8At(self.s, self.pos);
            if (!isIfsWhitespace(self.ifs, ch)) break;
            self.pos += ch.len;
        }
    }

    pub fn next(self: *IfsSplitter) ?[]const u8 {
        if (self.done) return null;
        if (self.ifs.len == 0) {
            self.done = true;
            return if (self.s.len > 0) self.s else null;
        }
        self.skipWs();
        if (self.pos >= self.s.len) {
            self.done = true;
            return null;
        }
        const start = self.pos;
        while (self.pos < self.s.len) {
            const ch = decodeUtf8At(self.s, self.pos);
            if (isIfsChar(self.ifs, ch)) break;
            self.pos += ch.len;
        }
        const field_end = self.pos;
        self.skipWs();
        if (self.pos < self.s.len) {
            const ch = decodeUtf8At(self.s, self.pos);
            if (isIfsChar(self.ifs, ch) and !isIfsWhitespace(self.ifs, ch)) {
                self.pos += ch.len;
                self.skipWs();
            }
        }
        return self.s[start..field_end];
    }
};

pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    return matchGlobImpl(pattern, text, 0, 0);
}

fn matchGlobImpl(pattern: []const u8, text: []const u8, p_idx: usize, t_idx: usize) bool {
    // end of pattern
    if (p_idx >= pattern.len) {
        return t_idx >= text.len;
    }

    // end of text
    if (t_idx >= text.len) {
        // remaining pattern must be all *
        for (pattern[p_idx..]) |c| {
            if (c != '*') return false;
        }
        return true;
    }

    const p_char = pattern[p_idx];

    // `\c` matches c literally (POSIX). Quoted pattern text reaches here
    // escaped this way (eval.zig patternFromWord): `[[ ax == a"*" ]]` is false.
    if (p_char == '\\' and p_idx + 1 < pattern.len) {
        const p_esc = decodeUtf8At(pattern, p_idx + 1);
        const t = decodeUtf8At(text, t_idx);
        if (p_esc.valid != t.valid or p_esc.cp != t.cp) return false;
        return matchGlobImpl(pattern, text, p_idx + 1 + p_esc.len, t_idx + t.len);
    }

    if (p_char == '*') {
        // Collapse consecutive `*` to prevent redundant backtracking (fuzz safety).
        var p_next = p_idx + 1;
        while (p_next < pattern.len and pattern[p_next] == '*') p_next += 1;
        // Try matching zero characters first, then one UTF-8 character.
        if (matchGlobImpl(pattern, text, p_next, t_idx)) {
            return true;
        }
        const t = decodeUtf8At(text, t_idx);
        return matchGlobImpl(pattern, text, p_next - 1, t_idx + t.len);
    } else if (p_char == '?') {
        // Match any single UTF-8 character.
        const t = decodeUtf8At(text, t_idx);
        return matchGlobImpl(pattern, text, p_idx + 1, t_idx + t.len);
    } else if (p_char == '[') {
        // Character class (supports leading `!`/`^`, leading literal `]`, and POSIX `[:...:]`).
        if (findBracketEnd(pattern, p_idx, true)) |close_idx| {
            const char_class = pattern[p_idx + 1 .. close_idx];
            const t = decodeUtf8At(text, t_idx);
            if (!matchCharClass(char_class, t)) return false;
            return matchGlobImpl(pattern, text, close_idx + 1, t_idx + t.len);
        }
        // Unclosed '[' matches literally.
        const t = decodeUtf8At(text, t_idx);
        if (!t.valid or t.cp != '[') return false;
        return matchGlobImpl(pattern, text, p_idx + 1, t_idx + t.len);
    } else {
        // Literal UTF-8 character.
        const p = decodeUtf8At(pattern, p_idx);
        const t = decodeUtf8At(text, t_idx);
        if (p.valid != t.valid or p.cp != t.cp) return false;
        return matchGlobImpl(pattern, text, p_idx + p.len, t_idx + t.len);
    }
}

fn matchCharClass(class: []const u8, ch: Utf8Char) bool {
    if (class.len == 0) return false;
    const negated = class[0] == '!' or class[0] == '^';
    const body = if (negated) class[1..] else class;
    return matchBracketBody(body, negated, ch);
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// free expanded glob results
pub fn freeGlobResults(allocator: std.mem.Allocator, results: [][]const u8) void {
    for (results) |item| {
        allocator.free(item);
    }
    allocator.free(results);
}

test "decodeUtf8At and prevUtf8Boundary handle valid and invalid UTF-8" {
    const s = "aก\xff🦀";
    try std.testing.expectEqual(Utf8Char{ .cp = 'a', .len = 1, .valid = true }, decodeUtf8At(s, 0));
    try std.testing.expectEqual(Utf8Char{ .cp = 0x0e01, .len = 3, .valid = true }, decodeUtf8At(s, 1));
    try std.testing.expectEqual(Utf8Char{ .cp = 0xff, .len = 1, .valid = false }, decodeUtf8At(s, 4));
    try std.testing.expectEqual(Utf8Char{ .cp = 0x1f980, .len = 4, .valid = true }, decodeUtf8At(s, 5));

    try std.testing.expectEqual(@as(usize, 5), prevUtf8Boundary(s, 9));
    try std.testing.expectEqual(@as(usize, 4), prevUtf8Boundary(s, 5));
    try std.testing.expectEqual(@as(usize, 1), prevUtf8Boundary(s, 4));
    try std.testing.expectEqual(@as(usize, 0), prevUtf8Boundary(s, 1));
    try std.testing.expectEqual(@as(usize, 0), prevUtf8Boundary(s, 0));
}

test "matchGlob handles UTF-8 wildcards, classes, escapes, and invalid bytes" {
    try std.testing.expect(matchGlob("?", "ก"));
    try std.testing.expect(matchGlob("?", "🦀"));
    try std.testing.expect(!matchGlob("?", "กข"));
    try std.testing.expect(matchGlob("??", "กข"));
    try std.testing.expect(matchGlob("[กขค]", "ก"));
    try std.testing.expect(!matchGlob("[กขค]", "ง"));
    try std.testing.expect(matchGlob("[ก-ฮ]", "ข"));
    try std.testing.expect(!matchGlob("[ก-ฮ]", "a"));
    try std.testing.expect(matchGlob("[!ก-ฮ]", "a"));
    try std.testing.expect(!matchGlob("[!ก-ฮ]", "ข"));
    try std.testing.expect(matchGlob("[🦀🐟]", "🦀"));
    try std.testing.expect(matchGlob("[]ก]", "]"));
    try std.testing.expect(matchGlob("[]ก]", "ก"));
    try std.testing.expect(matchGlob("[", "["));
    try std.testing.expect(matchGlob("\\ก", "ก"));
    try std.testing.expect(matchGlob("a***b", "aก🦀b"));
    // Invalid byte 0xE0 must never match valid U+00E0 ('à').
    try std.testing.expect(!matchGlob("à", "\xe0"));
    try std.testing.expect(!matchGlob("[à]", "\xe0"));
    try std.testing.expect(!matchGlob("[ -ÿ]", "\xe0"));
}

test "matchGlob handles POSIX character classes" {
    try std.testing.expect(matchGlob("[[:alpha:]]", "a"));
    try std.testing.expect(matchGlob("[[:alpha:]]", "é"));
    try std.testing.expect(matchGlob("[[:alpha:]]", "ก"));
    try std.testing.expect(!matchGlob("[[:alpha:]]", "5"));
    try std.testing.expect(matchGlob("[[:digit:]]", "5"));
    try std.testing.expect(!matchGlob("[[:digit:]]", "a"));
    try std.testing.expect(matchGlob("[[:alpha:][:digit:]]", "a"));
    try std.testing.expect(matchGlob("[[:alpha:][:digit:]]", "9"));
    try std.testing.expect(!matchGlob("[[:alpha:][:digit:]]", "!"));
    try std.testing.expect(matchGlob("[![:alnum:]]", "!"));
    try std.testing.expect(!matchGlob("[![:alnum:]]", "a"));
    try std.testing.expect(matchGlob("[[:alpha:]0-9]", "x"));
    try std.testing.expect(matchGlob("[[:alpha:]0-9]", "7"));
    try std.testing.expect(matchGlob("[][:alpha:]]", "]"));
    try std.testing.expect(matchGlob("[][:alpha:]]", "z"));
    try std.testing.expect(matchGlob("[[:upper:]]", "É"));
    try std.testing.expect(!matchGlob("[[:upper:]]", "é"));
    try std.testing.expect(matchGlob("[[:lower:]]", "é"));
    try std.testing.expect(!matchGlob("[[:lower:]]", "É"));
    try std.testing.expect(matchGlob("[[:space:]]", " "));
    try std.testing.expect(matchGlob("[[:space:]]", "　"));
    try std.testing.expect(matchGlob("[[:punct:]]", "!"));
    try std.testing.expect(!matchGlob("[[:punct:]]", "a"));
    try std.testing.expect(!matchGlob("[[:alpha:]]", "\xe0"));
    try std.testing.expect(matchGlob("[[:alpha:", "[[:alpha:"));
}

test "IfsSplitter handles POSIX and multibyte IFS" {
    var it1 = IfsSplitter.init("a:b::c:", ":");
    try std.testing.expectEqualStrings("a", it1.next().?);
    try std.testing.expectEqualStrings("b", it1.next().?);
    try std.testing.expectEqualStrings("", it1.next().?);
    try std.testing.expectEqualStrings("c", it1.next().?);
    try std.testing.expect(it1.next() == null);

    var it2 = IfsSplitter.init(" a : b :: c : ", " :");
    try std.testing.expectEqualStrings("a", it2.next().?);
    try std.testing.expectEqualStrings("b", it2.next().?);
    try std.testing.expectEqualStrings("", it2.next().?);
    try std.testing.expectEqualStrings("c", it2.next().?);
    try std.testing.expect(it2.next() == null);

    var it3 = IfsSplitter.init("·ก·ข··ค·", "·");
    try std.testing.expectEqualStrings("", it3.next().?);
    try std.testing.expectEqualStrings("ก", it3.next().?);
    try std.testing.expectEqualStrings("ข", it3.next().?);
    try std.testing.expectEqualStrings("", it3.next().?);
    try std.testing.expectEqualStrings("ค", it3.next().?);
    try std.testing.expect(it3.next() == null);

    var it4 = IfsSplitter.init("ขค", "ก");
    try std.testing.expectEqualStrings("ขค", it4.next().?);
    try std.testing.expect(it4.next() == null);

    var it5 = IfsSplitter.init("a🐟b", "🦀");
    try std.testing.expectEqualStrings("a🐟b", it5.next().?);
    try std.testing.expect(it5.next() == null);

    var it6 = IfsSplitter.init(":", ":");
    try std.testing.expectEqualStrings("", it6.next().?);
    try std.testing.expect(it6.next() == null);

    var it7 = IfsSplitter.init("::", ":");
    try std.testing.expectEqualStrings("", it7.next().?);
    try std.testing.expectEqualStrings("", it7.next().?);
    try std.testing.expect(it7.next() == null);

    var it8 = IfsSplitter.init("a b", "");
    try std.testing.expectEqualStrings("a b", it8.next().?);
    try std.testing.expect(it8.next() == null);

    var it9 = IfsSplitter.init("", " \t\n");
    try std.testing.expect(it9.next() == null);

    inline for ([_][]const u8{ "\r", "\x0b", "\x0c" }) |ws| {
        var it_ws = IfsSplitter.init(ws ++ ws ++ "a" ++ ws ++ ws ++ "b" ++ ws ++ ws, ws);
        try std.testing.expectEqualStrings("a", it_ws.next().?);
        try std.testing.expectEqualStrings("b", it_ws.next().?);
        try std.testing.expect(it_ws.next() == null);
    }
}
