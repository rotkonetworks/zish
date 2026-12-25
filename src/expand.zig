//! expand.zig — variable / parameter / command / arithmetic expansion.
//!
//! The heavy `$`-expansion implementation lifted out of Shell.zig. `allocOpt`
//! walks a word once, handling `$VAR`, `${VAR...}` in all its bash forms
//! (default/alt/assign/error, prefix/suffix strip, pattern replace, substring,
//! case, length, indirect, array), `$(( ))` arithmetic, `$( )` and backtick
//! command substitution, positional params, and tilde prefixes.
//!
//! These are free functions over `*Shell` rather than methods: the shell struct
//! stays the state owner (variables, exit code, arrays, command capture), while
//! the expansion grammar lives here where it can be read as one unit. Shell.zig
//! keeps thin `expandVariables*` wrappers that fast-path the no-expansion case
//! and delegate here. Circular import with Shell.zig is fine (eval.zig already
//! does it) — no comptime type cycle, only function references.

const std = @import("std");
const Shell = @import("Shell.zig");
const compat = @import("compat.zig");
const arith = @import("arith.zig");
const glob = @import("glob.zig");
const paramexp = @import("paramexp.zig");
const lexer = @import("lexer.zig");

/// Append the positional parameters ($1, $2, ...) joined for `which`:
/// $@ joins with a space; $* joins with the first character of IFS (a space
/// when IFS is unset, nothing when IFS is empty), as bash does for "$*".
/// The count is tracked in the "#" variable.
fn appendPositionalParams(sh: *Shell, result: *std.ArrayList(u8), which: u8) !void {
    const sep: []const u8 = if (which == '@')
        " "
    else if (sh.variables.get("IFS")) |ifs|
        (if (ifs.len > 0) ifs[0..glob.decodeUtf8At(ifs, 0).len] else "")
    else
        " ";
    const count_str = sh.variables.get("#") orelse return;
    const count = std.fmt.parseInt(usize, count_str, 10) catch return;
    var idx: usize = 1;
    while (idx <= count) : (idx += 1) {
        var num_buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{idx}) catch continue;
        if (sh.variables.get(num_str)) |val| {
            if (idx > 1 and sep.len > 0) try result.appendSlice(sh.allocator, sep);
            try result.appendSlice(sh.allocator, val);
        }
    }
}

/// Index just past the expansion that starts with '$' (or '`') at `at`.
/// Balanced over nested ${...}, $(...), quotes and backslashes.
pub fn expansionEnd(text: []const u8, at: usize) usize {
    if (text[at] == '`') {
        var j = at + 1;
        while (j < text.len) : (j += 1) {
            if (text[j] == '\\') {
                j += 1;
            } else if (text[j] == '`') return j + 1;
        }
        return text.len;
    }
    if (at + 1 >= text.len) return at + 1;
    const open = text[at + 1];
    if (open == '{' or open == '(') {
        const close: u8 = if (open == '{') '}' else ')';
        var depth: usize = 1;
        var j = at + 2;
        while (j < text.len) : (j += 1) {
            switch (text[j]) {
                '\\' => j += 1,
                '\'' => {
                    // single quotes are literal-to-the-next-quote in both forms
                    if (std.mem.indexOfScalarPos(u8, text, j + 1, '\'')) |q| j = q;
                },
                '"' => {
                    var k = j + 1;
                    while (k < text.len and text[k] != '"') : (k += 1) {
                        if (text[k] == '\\') k += 1;
                    }
                    j = @min(k, text.len - 1);
                },
                '`' => j = expansionEnd(text, j) - 1,
                else => |ch| {
                    if (ch == open) depth += 1;
                    if (ch == close) {
                        depth -= 1;
                        if (depth == 0) return j + 1;
                    }
                },
            }
        }
        return text.len;
    }
    if (std.ascii.isAlphabetic(open) or open == '_') {
        var j = at + 1;
        while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_')) j += 1;
        return j;
    }
    if (std.mem.indexOfScalar(u8, "@*#?$!-0123456789", open) != null) return at + 2;
    return at + 1; // a lone '$' is literal
}

/// The operand of `${x#pat}`, `${x%pat}` or `${x/pat/rep}` after quote
/// removal. As a pattern (`as_pattern`), quoted text is backslash-escaped so it
/// matches literally while unquoted text and unquoted expansion results stay
/// pattern characters: `${x%"*"}` strips a literal star, `${x%$p}` uses $p as
/// a pattern. As a plain word (the replacement), quotes are only removed.
/// Caller frees.
fn operandWord(sh: *Shell, raw: []const u8, as_pattern: bool) anyerror![]u8 {
    // Fast path: nothing to remove or expand.
    if (std.mem.indexOfAny(u8, raw, "'\"\\$`") == null) return sh.allocator.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(sh.allocator);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\'') {
            const end = std.mem.indexOfScalarPos(u8, raw, i + 1, '\'') orelse raw.len;
            try appendLit(sh, &out, raw[i + 1 .. end], as_pattern);
            i = @min(end + 1, raw.len);
        } else if (c == '"') {
            // Body up to the closing quote, dq escapes undone; nested
            // expansions copied whole and expanded below.
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(sh.allocator);
            var k = i + 1;
            while (k < raw.len and raw[k] != '"') {
                if (raw[k] == '\\' and k + 1 < raw.len) {
                    switch (raw[k + 1]) {
                        '$' => try body.append(sh.allocator, lexer.LIT_DOLLAR),
                        '`' => try body.append(sh.allocator, lexer.LIT_BACKTICK),
                        '"', '\\' => try body.append(sh.allocator, raw[k + 1]),
                        else => try body.appendSlice(sh.allocator, raw[k .. k + 2]),
                    }
                    k += 2;
                } else if (raw[k] == '$' or raw[k] == '`') {
                    const e = expansionEnd(raw, k);
                    try body.appendSlice(sh.allocator, raw[k..e]);
                    k = e;
                } else {
                    try body.append(sh.allocator, raw[k]);
                    k += 1;
                }
            }
            const v = try allocOpt(sh, body.items, false);
            defer sh.allocator.free(v);
            try appendLit(sh, &out, v, as_pattern);
            i = @min(k + 1, raw.len);
        } else if (c == '\\' and i + 1 < raw.len) {
            // Already the matcher's escape form; as a word, just the char.
            if (as_pattern) try out.appendSlice(sh.allocator, raw[i .. i + 2]) else try out.append(sh.allocator, raw[i + 1]);
            i += 2;
        } else if (c == '$' or c == '`') {
            const e = expansionEnd(raw, i);
            const v = try allocOpt(sh, raw[i..e], false);
            defer sh.allocator.free(v);
            try out.appendSlice(sh.allocator, v);
            i = e;
        } else {
            try out.append(sh.allocator, c);
            i += 1;
        }
    }
    return out.toOwnedSlice(sh.allocator);
}

fn appendLit(sh: *Shell, out: *std.ArrayList(u8), text: []const u8, escape: bool) !void {
    for (text) |c| {
        if (escape and (c == '*' or c == '?' or c == '[' or c == ']' or c == '\\')) try out.append(sh.allocator, '\\');
        try out.append(sh.allocator, c);
    }
}

pub const ArrayOp = struct {
    name: []const u8,
    is_star: bool,
    mod: []const u8,
};

pub const ArrayExpansion = struct {
    elements: [][]const u8,
    is_star: bool,

    pub fn deinit(self: ArrayExpansion, allocator: std.mem.Allocator) void {
        for (self.elements) |elem| allocator.free(elem);
        allocator.free(self.elements);
    }
};

fn isArrayMod(mod: []const u8) bool {
    if (mod.len == 0) return true;
    return switch (mod[0]) {
        '#', '%', '/', '^', ',' => true,
        ':' => paramexp.isSubstringOffset(mod[1..]),
        else => false,
    };
}

fn findClosingBrace(input: []const u8, start: usize) usize {
    var j = start;
    var depth: usize = 1;
    while (j < input.len and depth > 0) {
        if (input[j] == '\\' and j + 1 < input.len) {
            j += 2;
            continue;
        }
        if (input[j] == '{') {
            depth += 1;
        } else if (input[j] == '}') {
            depth -= 1;
            if (depth == 0) return j;
        }
        j += 1;
    }
    return j;
}

/// Parse `${NAME[@]<op>}` or `${NAME[*]<op>}` where `<op>` is empty or an
/// element-wise modifier (`#`, `%`, `/`, `^`, `,`, or `:offset[:len]`).
/// Default/alternate/assign/error modifiers return null so they stay with
/// `paramWithOperand` / scalar fallback.
pub fn parseArrayOp(exp: []const u8) ?ArrayOp {
    if (exp.len < 6 or !std.mem.startsWith(u8, exp, "${") or exp[exp.len - 1] != '}') return null;
    const body = exp[2 .. exp.len - 1];
    if (body.len == 0 or (!std.ascii.isAlphabetic(body[0]) and body[0] != '_')) return null;
    var i: usize = 1;
    while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) i += 1;
    if (i + 3 > body.len or body[i] != '[' or (body[i + 1] != '@' and body[i + 1] != '*') or body[i + 2] != ']') {
        return null;
    }
    const mod = body[i + 3 ..];
    if (!isArrayMod(mod)) return null;
    return .{
        .name = body[0..i],
        .is_star = body[i + 1] == '*',
        .mod = mod,
    };
}

const SliceBounds = struct { start: usize, end: usize };

fn sliceArrayBounds(total: usize, mod: []const u8) SliceBounds {
    var idx: usize = 1; // skip ':'
    while (idx < mod.len and (mod[idx] == ' ' or mod[idx] == '\t')) idx += 1;
    const offset = paramexp.parseOffsetExpr(mod, &idx);

    var length: ?i64 = null;
    if (idx < mod.len and mod[idx] == ':') {
        idx += 1;
        while (idx < mod.len and (mod[idx] == ' ' or mod[idx] == '\t')) idx += 1;
        length = paramexp.parseOffsetExpr(mod, &idx);
    }

    const start: usize = if (offset < 0) blk: {
        const abs_off = @abs(offset);
        if (abs_off > total) return .{ .start = total, .end = total };
        break :blk total - @as(usize, @intCast(abs_off));
    } else @min(std.math.cast(usize, offset) orelse total, total);

    const end: usize = if (length) |l| blk: {
        if (l < 0) break :blk start;
        break :blk @min(start +| (std.math.cast(usize, l) orelse total), total);
    } else total;

    return .{ .start = start, .end = end };
}

pub fn arrayOpIsEmpty(sh: *Shell, op: ArrayOp) bool {
    const total = sh.getArrayLen(op.name) orelse 0;
    if (total == 0) return true;
    if (op.mod.len > 0 and op.mod[0] == ':') {
        const b = sliceArrayBounds(total, op.mod);
        return b.start >= b.end;
    }
    return false;
}

pub fn expandArrayOp(sh: *Shell, op: ArrayOp) anyerror!ArrayExpansion {
    const raw_elems = sh.getArrayAll(op.name) orelse &.{};
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |elem| sh.allocator.free(elem);
        out.deinit(sh.allocator);
    }

    if (op.mod.len == 0) {
        try out.ensureTotalCapacity(sh.allocator, raw_elems.len);
        for (raw_elems) |elem| {
            try out.append(sh.allocator, try sh.allocator.dupe(u8, elem));
        }
    } else switch (op.mod[0]) {
        ':' => {
            const b = sliceArrayBounds(raw_elems.len, op.mod);
            try out.ensureTotalCapacity(sh.allocator, b.end - b.start);
            for (raw_elems[b.start..b.end]) |elem| {
                try out.append(sh.allocator, try sh.allocator.dupe(u8, elem));
            }
        },
        '#', '%' => {
            const is_prefix = op.mod[0] == '#';
            const greedy = op.mod.len > 1 and op.mod[1] == op.mod[0];
            const raw_pat = op.mod[if (greedy) 2 else 1 ..];
            const pat = try operandWord(sh, raw_pat, true);
            defer sh.allocator.free(pat);
            try out.ensureTotalCapacity(sh.allocator, raw_elems.len);
            for (raw_elems) |elem| {
                const s = if (is_prefix)
                    paramexp.stripPrefix(elem, pat, greedy)
                else
                    paramexp.stripSuffix(elem, pat, greedy);
                try out.append(sh.allocator, try sh.allocator.dupe(u8, s));
            }
        },
        '/' => {
            var idx: usize = 1;
            const replace_all = idx < op.mod.len and op.mod[idx] == '/';
            if (replace_all) idx += 1;
            var anchor: u8 = 0;
            if (!replace_all and idx < op.mod.len and (op.mod[idx] == '#' or op.mod[idx] == '%')) {
                anchor = op.mod[idx];
                idx += 1;
            }
            const pat_start = idx;
            var depth: usize = 0;
            while (idx < op.mod.len) {
                if (op.mod[idx] == '\\' and idx + 1 < op.mod.len) {
                    idx += 2;
                    continue;
                }
                if (op.mod[idx] == '{') {
                    depth += 1;
                } else if (op.mod[idx] == '}' and depth > 0) {
                    depth -= 1;
                } else if (op.mod[idx] == '/' and depth == 0) {
                    break;
                }
                idx += 1;
            }
            const raw_pat = op.mod[pat_start..idx];
            const raw_rep: []const u8 = if (idx < op.mod.len and op.mod[idx] == '/') op.mod[idx + 1 ..] else "";
            const pat = try operandWord(sh, raw_pat, true);
            defer sh.allocator.free(pat);
            const rep = try operandWord(sh, raw_rep, false);
            defer sh.allocator.free(rep);
            try out.ensureTotalCapacity(sh.allocator, raw_elems.len);
            for (raw_elems) |elem| {
                const replaced = try paramexp.patternReplaceAnchored(sh.allocator, elem, pat, rep, replace_all, anchor);
                errdefer sh.allocator.free(replaced);
                try out.append(sh.allocator, replaced);
            }
        },
        '^', ',' => {
            const upper = op.mod[0] == '^';
            const all = op.mod.len > 1 and op.mod[1] == op.mod[0];
            const raw_pat = op.mod[if (all) 2 else 1 ..];
            const pat = try operandWord(sh, raw_pat, true);
            defer sh.allocator.free(pat);
            try out.ensureTotalCapacity(sh.allocator, raw_elems.len);
            for (raw_elems) |elem| {
                const modified = try paramexp.modifyCase(sh.allocator, elem, upper, all, pat);
                errdefer sh.allocator.free(modified);
                try out.append(sh.allocator, modified);
            }
        },
        else => unreachable,
    }

    return .{
        .elements = try out.toOwnedSlice(sh.allocator),
        .is_star = op.is_star,
    };
}

fn arrayJoinSep(sh: *Shell, is_star: bool) []const u8 {
    if (!is_star) return " ";
    if (sh.variables.get("IFS")) |ifs| {
        return if (ifs.len > 0) ifs[0..glob.decodeUtf8At(ifs, 0).len] else "";
    }
    return " ";
}

fn joinArrayElements(allocator: std.mem.Allocator, elements: []const []const u8, sep: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (elements, 0..) |elem, idx| {
        if (idx > 0 and sep.len > 0) try buf.appendSlice(allocator, sep);
        try buf.appendSlice(allocator, elem);
    }
    return buf.toOwnedSlice(allocator);
}

// ${@:offset} / ${@:offset:len} — positional params starting at `offset`
// (1-based, like bash: offset 1 is $1), space-joined. `length` limits count.
fn appendPositionalSlice(sh: *Shell, result: *std.ArrayList(u8), offset: usize, length: ?usize) !void {
    const count_str = sh.variables.get("#") orelse return;
    const count = std.fmt.parseInt(usize, count_str, 10) catch return;
    const start = if (offset == 0) 1 else offset;
    const end = if (length) |l| @min(start + l, count + 1) else count + 1;
    var idx: usize = start;
    var emitted: usize = 0;
    while (idx < end and idx <= count) : (idx += 1) {
        var num_buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{idx}) catch continue;
        if (sh.variables.get(num_str)) |val| {
            if (emitted > 0) try result.append(sh.allocator, ' ');
            try result.appendSlice(sh.allocator, val);
            emitted += 1;
        }
    }
}

/// Resolve a tilde-prefix name (the text between '~' and the first '/') to a
/// home/directory path. Returns an owned allocation, or null when the prefix
/// is not a recognised tilde form (caller then leaves the '~' literal).
///   ""     -> $HOME
///   "+"    -> $PWD
///   "-"    -> $OLDPWD
///   "user" -> that user's home via getpwnam
fn tildePrefixHome(sh: *Shell, name: []const u8) ?[]u8 {
    if (name.len == 0) {
        const home = compat.getEnvVarOwned(sh.allocator, "HOME") catch return null;
        return home;
    }
    if (name.len == 1 and name[0] == '+') {
        if (getVarValue(sh, "PWD")) |pwd| return sh.allocator.dupe(u8, pwd) catch null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = compat.posix.getcwd(&buf) catch return null;
        return sh.allocator.dupe(u8, cwd) catch null;
    }
    if (name.len == 1 and name[0] == '-') {
        const old = getVarValue(sh, "OLDPWD") orelse
            (compat.posix.getenv("OLDPWD") orelse return null);
        return sh.allocator.dupe(u8, old) catch null;
    }
    // ~user via getpwnam
    var name_buf: [256]u8 = undefined;
    if (name.len >= name_buf.len) return null;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;
    const pw = std.c.getpwnam(name_buf[0..name.len :0]) orelse return null;
    const dir = pw.dir orelse return null;
    return sh.allocator.dupe(u8, std.mem.sliceTo(dir, 0)) catch null;
}

/// Split `a[expr]` into the array name and the subscript text. The closing
/// bracket is found by depth, not by the first `]`: a subscript may itself
/// contain one (`${a[${#a[@]}-1]}`), and taking the first match cut it to
/// `${#a[@` — which evaluated to 0 and quietly returned the wrong element.
pub fn splitSubscript(var_name: []const u8) ?struct { name: []const u8, index: []const u8 } {
    const open = std.mem.indexOfScalar(u8, var_name, '[') orelse return null;
    var depth: usize = 0;
    var i = open;
    while (i < var_name.len) : (i += 1) {
        if (var_name[i] == '[') depth += 1;
        if (var_name[i] == ']') {
            depth -= 1;
            if (depth == 0) {
                return .{ .name = var_name[0..open], .index = var_name[open + 1 .. i] };
            }
        }
    }
    return null;
}

/// An array subscript is an arithmetic expression, not a literal number:
/// `${a[i+1]}`, `${a[$((i+1))]}` and `${a[-1]}` are all bash. A negative index
/// counts from the end; one that falls off either end is an unset element
/// (null), which expands to nothing.
pub fn subscriptIndex(sh: *Shell, arr_name: []const u8, index_str: []const u8) !?usize {
    if (index_str.len == 0) return 0;
    const idx = try arith.evaluateArithSource(sh, index_str);
    if (idx >= 0) return @intCast(idx);
    const len = sh.getArrayLen(arr_name) orelse return null;
    const from_end = @as(i64, @intCast(len)) + idx;
    if (from_end < 0) return null;
    return @intCast(from_end);
}

fn getVarValue(sh: *Shell, key: []const u8) ?[]const u8 {
    return sh.variables.get(key);
}

/// Expand every `$`/backtick construct in `input`, allocating the result.
/// `expand_tilde` controls whether a leading `~` is treated as a home prefix
/// (false inside double quotes, where bash leaves `~` literal).
pub fn allocOpt(sh: *Shell, input: []const u8, expand_tilde: bool) ![]const u8 {

    // Simple variable expansion - replace $VAR with variable value
    var result = try std.ArrayList(u8).initCapacity(sh.allocator, input.len);
    defer result.deinit(sh.allocator);

    var i: usize = 0;

    // Tilde expansion at start of input: ~ ~/ ~user ~+ ~-
    if (expand_tilde and input.len > 0 and input[0] == '~') {
        // the prefix runs to the first '/' (or end of word)
        const slash = std.mem.indexOfScalar(u8, input, '/') orelse input.len;
        const name = input[1..slash]; // text between '~' and '/'
        if (tildePrefixHome(sh, name)) |home| {
            defer sh.allocator.free(home);
            try result.appendSlice(sh.allocator, home);
            i = slash; // continue after the prefix (keep the '/')
        }
    }

    while (i < input.len) {
        if (input[i] == '$' and i + 1 < input.len) {
            // Found variable expansion
            i += 1; // skip $

            // Handle special single-character variables first
            if (i < input.len and input[i] == '?') {
                var exit_code_buf: [8]u8 = undefined;
                const exit_code_str = std.fmt.bufPrint(&exit_code_buf, "{d}", .{sh.last_exit_code}) catch "0";
                try result.appendSlice(sh.allocator, exit_code_str);
                i += 1; // consume the ?
                continue;
            }

            // $# - number of positional parameters
            if (i < input.len and input[i] == '#') {
                const count = sh.variables.get("#") orelse "0";
                try result.appendSlice(sh.allocator, count);
                i += 1;
                continue;
            }

            // $@ and $* - all positional parameters joined with a space
            if (i < input.len and (input[i] == '@' or input[i] == '*')) {
                try appendPositionalParams(sh, &result, input[i]);
                i += 1;
                continue;
            }

            // $$ - shell process ID (temp-file idiom: /tmp/foo.$$)
            if (i < input.len and input[i] == '$') {
                var buf: [16]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{sh.shell_pid}) catch "0";
                try result.appendSlice(sh.allocator, s);
                i += 1;
                continue;
            }

            // $- - the shell's option letters (an empty string when none are
            // set, like bash). Never a variable lookup: `-` is not a name.
            if (i < input.len and input[i] == '-') {
                var flags_buf: [4]u8 = undefined;
                try result.appendSlice(sh.allocator, sh.optionFlags(&flags_buf));
                i += 1;
                continue;
            }

            // $! - PID of the most recent background command
            if (i < input.len and input[i] == '!') {
                if (sh.last_bg_pid != 0) {
                    var buf: [16]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d}", .{sh.last_bg_pid}) catch "";
                    try result.appendSlice(sh.allocator, s);
                }
                i += 1;
                continue;
            }

            // Check for $((arithmetic)) first
            if (i + 1 < input.len and input[i] == '(' and input[i+1] == '(') {
                i += 2; // skip ((
                const expr_start = i;

                // Find matching ))
                var paren_count: u32 = 2;
                while (i < input.len and paren_count > 0) {
                    if (input[i] == '(') {
                        paren_count += 1;
                    } else if (input[i] == ')') {
                        paren_count -= 1;
                        if (paren_count == 0) break;
                    }
                    i += 1;
                }

                if (paren_count == 0) {
                    const expr = input[expr_start..i-1];
                    i += 1; // consume final ) (first one was consumed in loop)

                    // Evaluate arithmetic expression (expansions first)
                    const arith_result = try arith.evaluateArithSource(sh, expr);
                    var buf: [32]u8 = undefined;
                    const result_str = std.fmt.bufPrint(&buf, "{d}", .{arith_result}) catch "0";
                    try result.appendSlice(sh.allocator, result_str);
                    continue;
                }
            }

            // Handle command substitution $(command)
            if (i < input.len and input[i] == '(') {
                i += 1; // skip (
                const cmd_start = i;

                // Find the matching ')' with the shared, quote-aware scanner
                // (a quoted paren in the body is not a delimiter).
                const end = expansionEnd(input, cmd_start - 2);
                const closed = end <= input.len and end > cmd_start and input[end - 1] == ')';
                if (closed) i = end - 1;

                if (closed) {
                    const command = input[cmd_start..i];
                    i += 1; // consume )

                    // Execute command and capture output
                    const cmd_output = executeCommandAndCapture(sh, command) catch "";
                    defer if (cmd_output.len > 0) sh.allocator.free(cmd_output);
                    try result.appendSlice(sh.allocator, std.mem.trimEnd(u8, cmd_output, "\n"));
                    continue;
                } else {
                    // Unmatched parens, treat as regular text
                    try result.append(sh.allocator, '$');
                    try result.append(sh.allocator, '(');
                    i = cmd_start;
                    continue;
                }
            }

            // Handle ${VAR} and ${VAR:-default} syntax
            if (i < input.len and input[i] == '{') {
                i += 1; // skip {

                // ${-} is the same parameter as $-, in braced form.
                if (i + 1 < input.len and input[i] == '-' and input[i + 1] == '}') {
                    var flags_buf: [4]u8 = undefined;
                    try result.appendSlice(sh.allocator, sh.optionFlags(&flags_buf));
                    i += 2;
                    continue;
                }

                // ${!name} - indirect expansion: the value of `name` names the
                // variable to expand (e.g. ref=v; ${!ref} yields $v).
                if (i < input.len and input[i] == '!') {
                    const after = if (i + 1 < input.len) input[i + 1] else 0;
                    // Only plain ${!name} here; leave ${!} ($!) and the
                    // ${!prefix*}/${!arr[@]} forms to fall through unchanged.
                    if (after != '}' and after != 0) {
                        i += 1; // skip !
                        const ref_start = i;
                        while (i < input.len and input[i] != '}') i += 1;
                        const ref_name = input[ref_start..i];
                        if (i < input.len and input[i] == '}') i += 1;

                        const indirect = sh.variables.get(ref_name) orelse "";
                        if (indirect.len > 0) {
                            if (sh.variables.get(indirect)) |v| {
                                try result.appendSlice(sh.allocator, v);
                            } else if (compat.getEnvVarOwned(sh.allocator, indirect)) |val| {
                                try result.appendSlice(sh.allocator, val);
                                sh.allocator.free(val);
                            } else |_| {}
                        }
                        continue;
                    }
                }

                // Check for ${#VAR} or ${#arr[@]} length expansion
                if (i < input.len and input[i] == '#') {
                    i += 1; // skip #
                    const name_start = i;
                    // The name runs to its own `}` — but a subscript can hold a
                    // whole expansion of its own (`${#a[${#a[@]}-1]}`), so a
                    // nested `${` is skipped as a unit, not stopped at.
                    var brace_depth: usize = 0;
                    while (i < input.len and (input[i] != '}' or brace_depth > 0)) {
                        if (input[i] == '$' and i + 1 < input.len and input[i + 1] == '{') {
                            brace_depth += 1;
                            i += 2;
                            continue;
                        }
                        if (input[i] == '}' and brace_depth > 0) brace_depth -= 1;
                        i += 1;
                    }
                    const var_name = input[name_start..i];
                    if (i < input.len and input[i] == '}') i += 1;

                    // ${#} is the positional-parameter count ($#), not a length.
                    if (var_name.len == 0) {
                        const count = sh.variables.get("#") orelse "0";
                        try result.appendSlice(sh.allocator, count);
                        continue;
                    }

                    var var_len: usize = 0;

                    // check for array length: ${#arr[@]} or ${#arr[*]}
                    if (std.mem.endsWith(u8, var_name, "[@]") or std.mem.endsWith(u8, var_name, "[*]")) {
                        const arr_name = var_name[0 .. var_name.len - 3];
                        if (sh.getArrayLen(arr_name)) |len| {
                            var_len = len;
                        }
                    } else if (splitSubscript(var_name)) |sub| {
                        // ${#arr[n]} - length of element
                        if (try subscriptIndex(sh, sub.name, sub.index)) |idx| {
                            if (sh.getArrayElement(sub.name, idx)) |elem| {
                                var_len = paramexp.utf8CharCount(elem);
                            }
                        }
                    } else {
                        // regular variable length
                        if (sh.variables.get(var_name)) |value| {
                            var_len = paramexp.utf8CharCount(value);
                        } else if (compat.getEnvVarOwned(sh.allocator, var_name)) |val| {
                            var_len = paramexp.utf8CharCount(val);
                            sh.allocator.free(val);
                        } else |_| {}
                    }

                    var len_buf: [20]u8 = undefined;
                    const len_str = std.fmt.bufPrint(&len_buf, "{d}", .{var_len}) catch "0";
                    try result.appendSlice(sh.allocator, len_str);
                    continue;
                }

                // ${@} and ${*} - all positional parameters
                if (i < input.len and (input[i] == '@' or input[i] == '*')) {
                    const which = input[i];
                    i += 1;
                    if (i < input.len and input[i] == '}') {
                        i += 1;
                        try appendPositionalParams(sh, &result, which);
                        continue;
                    }
                    // ${@:offset} / ${@:offset:len} - positional-parameter slice.
                    if (i < input.len and input[i] == ':') {
                        i += 1;
                        const off_start = i;
                        while (i < input.len and input[i] != '}' and input[i] != ':') i += 1;
                        const off_str = std.mem.trim(u8, input[off_start..i], " ");
                        var length: ?usize = null;
                        if (i < input.len and input[i] == ':') {
                            i += 1;
                            const len_start = i;
                            while (i < input.len and input[i] != '}') i += 1;
                            length = std.fmt.parseInt(usize, std.mem.trim(u8, input[len_start..i], " "), 10) catch null;
                        }
                        if (i < input.len and input[i] == '}') i += 1;
                        const offset = std.fmt.parseInt(usize, off_str, 10) catch 0;
                        try appendPositionalSlice(sh, &result, offset, length);
                        continue;
                    }
                    // Not a plain ${@}/${*}; rewind and fall through.
                    i -= 1;
                }

                const name_start = i;

                // Find end of variable name or modifier.
                // Stop at: } : - + ? = # % / ^ , — except inside a subscript,
                // which belongs to the name and is an arithmetic expression in
                // its own right: `${a[i+1]}` and `${a[$((i+1))]}` both contain
                // stop characters, and scanning for them blindly cut the name
                // to `a[i` and expanded to nothing.
                while (i < input.len and input[i] != '}' and input[i] != ':' and
                    input[i] != '-' and input[i] != '+' and input[i] != '?' and
                    input[i] != '=' and input[i] != '#' and input[i] != '%' and
                    input[i] != '/' and input[i] != '^' and input[i] != ',')
                {
                    if (input[i] == '[') {
                        var depth: usize = 0;
                        while (i < input.len) : (i += 1) {
                            if (input[i] == '[') depth += 1;
                            if (input[i] == ']') {
                                depth -= 1;
                                if (depth == 0) {
                                    i += 1;
                                    break;
                                }
                            }
                        }
                        continue;
                    }
                    i += 1;
                }

                const var_name = input[name_start..i];

                // Look up variable value first (needed for all modifiers)
                var var_value: ?[]const u8 = null;
                var owned_value: ?[]const u8 = null;
                defer if (owned_value) |v| sh.allocator.free(v);

                // check for array expansion: ${arr[@]} or ${arr[*]} or ${arr[n]}
                if (std.mem.endsWith(u8, var_name, "[@]") or std.mem.endsWith(u8, var_name, "[*]")) {
                    const is_star = std.mem.endsWith(u8, var_name, "[*]");
                    const arr_name = var_name[0 .. var_name.len - 3];
                    const close_idx = findClosingBrace(input, i);
                    const mod = input[i..close_idx];
                    if (isArrayMod(mod)) {
                        i = if (close_idx < input.len and input[close_idx] == '}') close_idx + 1 else close_idx;
                        const expanded = try expandArrayOp(sh, .{
                            .name = arr_name,
                            .is_star = is_star,
                            .mod = mod,
                        });
                        defer expanded.deinit(sh.allocator);
                        const sep = arrayJoinSep(sh, is_star);
                        for (expanded.elements, 0..) |elem, idx| {
                            if (idx > 0 and sep.len > 0) try result.appendSlice(sh.allocator, sep);
                            try result.appendSlice(sh.allocator, elem);
                        }
                        continue;
                    }
                    // Default/alternate modifiers (`${arr[@]:-x}` etc.): join
                    // existing elements if non-empty and fall through.
                    if (sh.getArrayAll(arr_name)) |elements| {
                        if (elements.len > 0) {
                            const joined = try joinArrayElements(sh.allocator, elements, arrayJoinSep(sh, is_star));
                            owned_value = joined;
                            var_value = joined;
                        }
                    }
                } else if (splitSubscript(var_name)) |sub| {
                    // array element: ${arr[n]}
                    if (try subscriptIndex(sh, sub.name, sub.index)) |idx| {
                        if (sh.getArrayElement(sub.name, idx)) |elem| {
                            var_value = elem;
                        }
                    }
                } else {
                    // regular scalar variable
                    if (sh.variables.get(var_name)) |value| {
                        var_value = value;
                    } else {
                        const env_value = compat.getEnvVarOwned(sh.allocator, var_name) catch null;
                        if (env_value) |val| {
                            owned_value = val;
                            var_value = val;
                        }
                    }
                }

                // Handle different modifiers
                if (i < input.len and input[i] == '#') {
                    // ${VAR#pattern} or ${VAR##pattern} - remove prefix
                    i += 1;
                    const greedy = i < input.len and input[i] == '#';
                    if (greedy) i += 1;

                    const pattern_start = i;
                    while (i < input.len and input[i] != '}') i += 1;
                    const raw_pattern = input[pattern_start..i];
                    if (i < input.len and input[i] == '}') i += 1;

                    // Quote removal, variables, literal quoted parts.
                    const pattern = try operandWord(sh, raw_pattern, true);
                    defer sh.allocator.free(pattern);

                    if (var_value) |v| {
                        const stripped = paramexp.stripPrefix(v, pattern, greedy);
                        try result.appendSlice(sh.allocator, stripped);
                    }
                } else if (i < input.len and input[i] == '%') {
                    // ${VAR%pattern} or ${VAR%%pattern} - remove suffix
                    i += 1;
                    const greedy = i < input.len and input[i] == '%';
                    if (greedy) i += 1;

                    const pattern_start = i;
                    while (i < input.len and input[i] != '}') i += 1;
                    const raw_pattern = input[pattern_start..i];
                    if (i < input.len and input[i] == '}') i += 1;

                    // Quote removal, variables, literal quoted parts.
                    const pattern = try operandWord(sh, raw_pattern, true);
                    defer sh.allocator.free(pattern);

                    if (var_value) |v| {
                        const stripped = paramexp.stripSuffix(v, pattern, greedy);
                        try result.appendSlice(sh.allocator, stripped);
                    }
                } else if (i < input.len and input[i] == '/') {
                    // ${VAR/pattern/replacement}   - replace first match
                    // ${VAR//pattern/replacement}  - replace all matches
                    // ${VAR/#pattern/replacement}  - anchor at start
                    // ${VAR/%pattern/replacement}  - anchor at end
                    i += 1;
                    const replace_all = i < input.len and input[i] == '/';
                    if (replace_all) i += 1;

                    var anchor: u8 = 0; // 0 = none, '#' = start, '%' = end
                    if (!replace_all and i < input.len and (input[i] == '#' or input[i] == '%')) {
                        anchor = input[i];
                        i += 1;
                    }

                    const pattern_start = i;
                    while (i < input.len and input[i] != '/' and input[i] != '}') {
                        // `\/` is a literal slash in the pattern, not the separator.
                        i += if (input[i] == '\\' and i + 1 < input.len) 2 else 1;
                    }
                    const pattern = input[pattern_start..i];

                    var replacement: []const u8 = "";
                    if (i < input.len and input[i] == '/') {
                        i += 1;
                        const repl_start = i;
                        while (i < input.len and input[i] != '}') i += 1;
                        replacement = input[repl_start..i];
                    }
                    if (i < input.len and input[i] == '}') i += 1;

                    const pat = try operandWord(sh, pattern, true);
                    defer sh.allocator.free(pat);
                    const rep = try operandWord(sh, replacement, false);
                    defer sh.allocator.free(rep);
                    if (var_value) |v| {
                        const replaced = try paramexp.patternReplaceAnchored(sh.allocator, v, pat, rep, replace_all, anchor);
                        defer sh.allocator.free(replaced);
                        try result.appendSlice(sh.allocator, replaced);
                    }
                } else if (i < input.len and input[i] == ':' and paramexp.isSubstringOffset(input[i + 1 ..])) {
                    // ${VAR:offset} or ${VAR:offset:length} - substring.
                    // Note: ${VAR:-x}, ${VAR:=x}, ${VAR:+x}, ${VAR:?x} are default/alt/assign/error
                    // operators, NOT substring; a negative offset must be written as `${VAR: -n}`
                    // (with a space) or `${VAR:(-n)}`.
                    i += 1;
                    // Skip optional leading whitespace before the offset expression.
                    while (i < input.len and (input[i] == ' ' or input[i] == '\t')) i += 1;
                    const offset = paramexp.parseOffsetExpr(input, &i);

                    var length: ?i64 = null;
                    if (i < input.len and input[i] == ':') {
                        i += 1;
                        while (i < input.len and (input[i] == ' ' or input[i] == '\t')) i += 1;
                        length = paramexp.parseOffsetExpr(input, &i);
                    }
                    if (i < input.len and input[i] == '}') i += 1;

                    if (var_value) |v| {
                        try result.appendSlice(sh.allocator, paramexp.utf8Slice(v, offset, length));
                    }
                } else if (i < input.len and (input[i] == '^' or input[i] == ',')) {
                    // ${VAR^pat} ${VAR^^pat} ${VAR,pat} ${VAR,,pat} - Unicode case modification (bash).
                    const op = input[i];
                    i += 1;
                    const all = i < input.len and input[i] == op;
                    if (all) i += 1;
                    const pat_start = i;
                    const close_idx = findClosingBrace(input, i);
                    const raw_pat = input[pat_start..close_idx];
                    i = if (close_idx < input.len and input[close_idx] == '}') close_idx + 1 else close_idx;

                    if (var_value) |v| {
                        const pat = try operandWord(sh, raw_pat, true);
                        defer sh.allocator.free(pat);
                        const modified = try paramexp.modifyCase(sh.allocator, v, op == '^', all, pat);
                        defer sh.allocator.free(modified);
                        try result.appendSlice(sh.allocator, modified);
                    }
                } else {
                    // Original modifier handling: ${VAR:-default}, ${VAR:+alt}, ${VAR:?error}
                    var modifier: u8 = 0;
                    var has_colon = false;
                    var default_value: []const u8 = "";

                    if (i < input.len and input[i] == ':') {
                        has_colon = true;
                        i += 1;
                    }

                    if (i < input.len and (input[i] == '-' or input[i] == '+' or input[i] == '?' or input[i] == '=')) {
                        modifier = input[i];
                        i += 1;

                        // Find the default/alternate value up to closing }
                        const val_start = i;
                        var brace_depth: u32 = 1;
                        while (i < input.len and brace_depth > 0) {
                            if (input[i] == '{') brace_depth += 1;
                            if (input[i] == '}') brace_depth -= 1;
                            if (brace_depth > 0) i += 1;
                        }
                        default_value = input[val_start..i];
                    }

                    // Skip closing }
                    if (i < input.len and input[i] == '}') i += 1;

                    // Apply modifier
                    const is_set = var_value != null;
                    const is_empty = if (var_value) |v| v.len == 0 else true;
                    const use_default = if (has_colon) !is_set or is_empty else !is_set;

                    switch (modifier) {
                        '-' => {
                            // ${VAR:-default} or ${VAR-default}
                            if (use_default) {
                                // Recursively expand the default value
                                const expanded_default = try allocOpt(sh, default_value, true);
                                defer sh.allocator.free(expanded_default);
                                try result.appendSlice(sh.allocator, expanded_default);
                            } else if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            }
                        },
                        '+' => {
                            // ${VAR:+alternate} or ${VAR+alternate}
                            if (!use_default) {
                                const expanded_alt = try allocOpt(sh, default_value, true);
                                defer sh.allocator.free(expanded_alt);
                                try result.appendSlice(sh.allocator, expanded_alt);
                            }
                        },
                        '=' => {
                            // ${VAR:=word} or ${VAR=word} - assign default if unset (or empty w/ colon)
                            if (use_default) {
                                const expanded_default = try allocOpt(sh, default_value, expand_tilde);
                                // Assign to the shell variable, then use it.
                                const name_copy = try sh.allocator.dupe(u8, var_name);
                                if (sh.variables.fetchRemove(name_copy)) |old| {
                                    sh.allocator.free(old.key);
                                    sh.allocator.free(old.value);
                                }
                                sh.variables.put(name_copy, expanded_default) catch {
                                    sh.allocator.free(name_copy);
                                    sh.allocator.free(expanded_default);
                                };
                                try result.appendSlice(sh.allocator, expanded_default);
                            } else if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            }
                        },
                        '?' => {
                            // ${VAR:?error} or ${VAR?error}
                            if (use_default) {
                                std.debug.print("zish: {s}: {s}\n", .{ var_name, if (default_value.len > 0) default_value else "parameter not set" });
                                return error.ParameterNotSet;
                            } else if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            }
                        },
                        else => {
                            // No modifier, just ${VAR}
                            if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            } else if (sh.opt_nounset) {
                                std.debug.print("zish: {s}: unbound variable\n", .{var_name});
                                return error.UnboundVariable;
                            }
                        },
                    }
                }
            } else {
                // Simple $VAR without braces
                const name_start = i;
                // Find end of variable name (alphanumeric + underscore)
                while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '_')) {
                    i += 1;
                }

                if (i > name_start) {
                    const var_name = input[name_start..i];

                    // Look up variable
                    if (sh.variables.get(var_name)) |value| {
                        try result.appendSlice(sh.allocator, value);
                    } else {
                        // Try environment variable
                        const env_value = compat.getEnvVarOwned(sh.allocator, var_name) catch null;
                        if (env_value) |val| {
                            defer sh.allocator.free(val);
                            try result.appendSlice(sh.allocator, val);
                        } else if (sh.opt_nounset) {
                            // nounset: error on unbound variable
                            std.debug.print("zish: {s}: unbound variable\n", .{var_name});
                            return error.UnboundVariable;
                        }
                        // If no variable found and nounset not set, leave empty
                    }
                } else {
                    // Just a lone $, keep it
                    try result.append(sh.allocator, '$');
                }
            }
        } else if (input[i] == '`') {
            // Handle backtick command substitution
            i += 1; // skip `
            const cmd_start = i;

            // Find matching closing backtick
            while (i < input.len and input[i] != '`') {
                i += 1;
            }

            if (i < input.len) {
                const command = input[cmd_start..i];
                i += 1; // consume closing `

                // Execute command and capture output
                const cmd_output = executeCommandAndCapture(sh, command) catch "";
                defer if (cmd_output.len > 0) sh.allocator.free(cmd_output);
                try result.appendSlice(sh.allocator, std.mem.trimEnd(u8, cmd_output, "\n"));
            } else {
                // Unmatched backtick, treat as regular text
                try result.append(sh.allocator, '`');
                i = cmd_start;
            }
        } else if (input[i] == lexer.QUOTE_BEGIN or input[i] == lexer.QUOTE_END) {
            // Quoted-region markers only matter to field splitting (eval.zig
            // walkWord); a flat expansion drops them.
            i += 1;
        } else if (input[i] == lexer.LIT_DOLLAR) {
            // Escaped '$' - emit literally, do not expand.
            try result.append(sh.allocator, '$');
            i += 1;
        } else if (input[i] == lexer.LIT_BACKTICK) {
            // Escaped '`' - emit literally, do not run as command substitution.
            try result.append(sh.allocator, '`');
            i += 1;
        } else if (input[i] == lexer.LIT_CTRL and i + 1 < input.len) {
            // Escaped literal control byte 0x01..0x05 from mixed-word $'...'.
            try result.append(sh.allocator, input[i + 1] -% 0x40);
            i += 2;
        } else {
            try result.append(sh.allocator, input[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice(sh.allocator);
}

// ---------------------------------------------------------------------------
// Command substitution backend
//
// $(...) and `...` capture a command's stdout. These live here because command
// substitution is part of expansion; they drive the shell's own evaluator
// (sh.executeCommandInternal) so shell-local variables, functions, and builtins
// behave exactly as in an interactive session, and only fall back to /bin/sh
// when the internal path errors.
// ---------------------------------------------------------------------------

pub fn executeCommandAndCapture(sh: *Shell, command: []const u8) ![]const u8 {
    // Execute a command and capture its output using zish's own evaluator so
    // that shell-local variables, functions, nested substitutions and builtins
    // (echo, printf, ...) behave exactly as in an interactive session.
    const trimmed_cmd = std.mem.trim(u8, command, " \t\n\r");
    if (trimmed_cmd.len == 0) return sh.allocator.dupe(u8, "");

    // pwd fast path (pure builtin, no output-affecting state)
    if (std.mem.eql(u8, trimmed_cmd, "pwd")) {
        var buf: [4096]u8 = undefined;
        const cwd = compat.posix.getcwd(&buf) catch return sh.allocator.dupe(u8, "");
        return sh.allocator.dupe(u8, cwd);
    }

    return captureInternal(sh, trimmed_cmd) catch
        executeExternalAndCapture(sh, trimmed_cmd) catch
        sh.allocator.dupe(u8, "");
}

/// Run a command through zish's own evaluator with stdout captured, returning
/// the output. stdout is restored afterwards.
///
/// The capture sink is an unlinked temp file, not a pipe. This is the whole
/// point: a regular file never blocks on `write`, so a command emitting more
/// than a pipe buffer (64 KiB) cannot deadlock — which a pipe would, because
/// `executeCommandInternal` runs the command and `waitpid`s for it on this same
/// thread, with nothing draining the pipe until after it returns. Draining the
/// pipe on a background thread would make the shell briefly multi-threaded while
/// it `fork`s to exec — a latent deadlock (a child inheriting a mutex the
/// vanished reader thread held). No thread means the bug class cannot occur.
///
/// The file is created O_EXCL with a random name and unlinked immediately, so
/// there is no on-disk artifact and no symlink/TOCTOU window: after the create
/// only our fd reaches the inode. It costs no more than the pipe+thread it
/// replaces — an unlinked tmpfs file versus a `clone` per substitution.
/// An unlinked O_EXCL temp file for capturing command output. A regular file
/// never blocks on `write`, so a command emitting more than a pipe buffer
/// cannot deadlock a single-threaded reader-after-the-fact; unlinked
/// immediately, only the returned fd reaches the inode (no symlink/TOCTOU
/// window). Shared by command substitution and the session tool-child runner.
pub fn createCaptureFile() !compat.posix.fd_t {
    const O = compat.posix.O;
    var rnd: [8]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    var attempt: u8 = 0;
    while (true) {
        compat.posix.randomBytes(&rnd);
        const path = std.fmt.bufPrintSentinel(&name_buf, "/tmp/zish_capture_{s}", .{std.fmt.bytesToHex(rnd, .lower)}, 0) catch return error.NameTooLong;
        if (compat.posix.openZ(path.ptr, O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600)) |fd| {
            std.Io.Dir.deleteFileAbsolute(compat.io(), path) catch {};
            return fd;
        } else |err| {
            attempt += 1;
            if (err == error.PathAlreadyExists and attempt < 8) continue;
            return err;
        }
    }
}

fn captureInternal(sh: *Shell, command: []const u8) ![]const u8 {
    const capfd = try createCaptureFile();
    defer compat.posix.close(capfd);

    // Park the backup at fd >= 10 with CLOEXEC (like the redirect backups in
    // eval.zig): a plain dup() lands at fd 3, where a user redirect `3>file`
    // inside the captured command would clobber it, and a non-CLOEXEC backup
    // of the terminal would leak into every child the capture spawns.
    const stdout_backup = try compat.posix.dupHighCloexec(compat.posix.STDOUT_FILENO);
    defer compat.posix.close(stdout_backup);

    // Flush pending buffered stdout before swapping the fd so it lands on the
    // terminal, not in the capture.
    sh.stdout().flush() catch {};
    try compat.posix.dup2(capfd, compat.posix.STDOUT_FILENO);

    // executeCommand, not executeCommandInternal: it owns heredoc
    // preprocessing, so "$(cat <<'EOF' ... EOF)" (the git commit -m idiom)
    // gets its body instead of running each body line as a command.
    _ = sh.executeCommand(command) catch {};
    sh.stdout().flush() catch {};

    // Restore stdout, then read the capture back from the start.
    compat.posix.dup2(stdout_backup, compat.posix.STDOUT_FILENO) catch {};
    _ = compat.posix.lseek(capfd, 0, 0) catch return error.SeekFailed; // SEEK_SET

    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(sh.allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = compat.posix.read(capfd, &tmp) catch break;
        if (n == 0) break;
        try buffer.appendSlice(sh.allocator, tmp[0..n]);
    }
    return buffer.toOwnedSlice(sh.allocator);
}

fn executeExternalAndCapture(sh: *Shell, command: []const u8) ![]const u8 {
    // Execute external command and capture output
    const result = try std.process.run(sh.allocator, compat.io(), .{
        .argv = &[_][]const u8{ "/bin/sh", "-c", command },
        .stdout_limit = .limited(4096),
    });
    defer sh.allocator.free(result.stderr);

    return result.stdout; // caller owns this memory
}
