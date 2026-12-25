//! prompt.zig — PS1 escape expansion and prompt building, extracted from
//! Shell.zig. Coupled to the shell only for allocator/last_exit_code/vi-mode/
//! variables via the passed *Shell.
const std = @import("std");
const compat = @import("compat.zig");
const posix = compat.posix;
const Shell = @import("Shell.zig");
const unicode = @import("unicode.zig");

pub const PROMPT_BUF_SIZE = 1024;

pub const PromptInfo = struct {
    slice: []const u8,
    visible_len: u16,
};

fn safePrefixLen(s: []const u8, max_bytes: usize) usize {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            const next = unicode.skipEscape(s, i);
            if (next > max_bytes) break;
            i = next;
            continue;
        }
        const clen = unicode.utf8CharLen(s, i);
        if (clen == 0 or i + clen > max_bytes) break;
        i += clen;
    }
    return i;
}

/// Advance visible column count across `s`, skipping ANSI escapes, resetting
/// to 0 on CR/LF, expanding tabs to 8-column stops, and saturating at u16 max.
fn advanceVisibleWidth(cur: u16, s: []const u8) u16 {
    var v: usize = cur;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == 0x1b) {
            i = unicode.skipEscape(s, i);
            continue;
        }
        if (c == '\n' or c == '\r') {
            v = 0;
            i += 1;
            continue;
        }
        if (c == '\t') {
            v = ((v / 8) + 1) * 8;
            i += 1;
            continue;
        }
        const cl = unicode.nextCluster(s, i);
        v += cl.width;
        i += cl.byte_len;
    }
    return @intCast(@min(v, std.math.maxInt(u16)));
}

// Expand a bash-style PS1 string into `buf`, honouring the common backslash
// escapes. `\[` / `\]` mark non-printing regions whose bytes are emitted but
// excluded from the visible-width count. Returns the rendered prompt.
fn expandPS1(allocator: std.mem.Allocator, ps1: []const u8, buf: *[PROMPT_BUF_SIZE]u8) PromptInfo {
    var len: usize = 0;
    var visible: u16 = 0;
    var nonprint = false; // inside a \[ ... \] region
    var np_start: ?usize = null;
    var truncated = false;

    const put = struct {
        fn f(b: *[PROMPT_BUF_SIZE]u8, l: *usize, v: *u16, np: bool, trunc: *bool, s: []const u8) void {
            if (trunc.* or s.len == 0) return;
            const avail = b.len -| l.*;
            if (avail == 0) {
                trunc.* = true;
                return;
            }
            if (np and s.len > avail) {
                trunc.* = true;
                return;
            }
            const take = if (s.len > avail) safePrefixLen(s, avail) else s.len;
            if (take < s.len) trunc.* = true;
            if (take == 0) return;
            @memcpy(b[l.* .. l.* + take], s[0..take]);
            l.* += take;
            if (!np) v.* = advanceVisibleWidth(v.*, s[0..take]);
        }
    }.f;

    var i: usize = 0;
    while (i < ps1.len and !truncated) {
        const c = ps1[i];
        if (c != '\\') {
            if (c == 0x1b) {
                const next = unicode.skipEscape(ps1, i);
                put(buf, &len, &visible, true, &truncated, ps1[i..next]);
                i = next;
                continue;
            }
            const cl = unicode.nextCluster(ps1, i);
            put(buf, &len, &visible, nonprint, &truncated, ps1[i .. i + cl.byte_len]);
            i += cl.byte_len;
            continue;
        }
        // backslash escape
        i += 1;
        if (i >= ps1.len) {
            put(buf, &len, &visible, nonprint, &truncated, "\\");
            break;
        }
        const e = ps1[i];
        i += 1;
        switch (e) {
            '[' => {
                if (!nonprint) np_start = len;
                nonprint = true;
            },
            ']' => {
                nonprint = false;
                np_start = null;
            },
            '\\' => put(buf, &len, &visible, nonprint, &truncated, "\\"),
            'n' => put(buf, &len, &visible, nonprint, &truncated, "\n"),
            'r' => put(buf, &len, &visible, nonprint, &truncated, "\r"),
            't' => { // HH:MM:SS (UTC)
                var tb: [16]u8 = undefined;
                put(buf, &len, &visible, nonprint, &truncated, ps1Time(&tb));
            },
            'd' => { // Weekday Mon DD (UTC)
                var db: [32]u8 = undefined;
                put(buf, &len, &visible, nonprint, &truncated, ps1Date(&db));
            },
            'u' => {
                const user = compat.getEnvVarOwned(allocator, "USER") catch "";
                defer if (user.len > 0) allocator.free(user);
                put(buf, &len, &visible, nonprint, &truncated, user);
            },
            'h', 'H' => {
                var hb: [posix.HOST_NAME_MAX]u8 = undefined;
                const host = posix.gethostname(&hb) catch "localhost";
                const out = if (e == 'h') blk: {
                    const dot = std.mem.indexOfScalar(u8, host, '.') orelse host.len;
                    break :blk host[0..dot];
                } else host;
                put(buf, &len, &visible, nonprint, &truncated, out);
            },
            'w', 'W' => {
                var cwd_buf: [256]u8 = undefined;
                const cwd = posix.getcwd(&cwd_buf) catch "?";
                const home = compat.getEnvVarOwned(allocator, "HOME") catch null;
                defer if (home) |h| allocator.free(h);
                if (e == 'w') {
                    var pb: [256]u8 = undefined;
                    const disp = if (home) |h| dblk: {
                        if (std.mem.eql(u8, cwd, h)) break :dblk "~";
                        if (std.mem.startsWith(u8, cwd, h) and cwd.len > h.len and cwd[h.len] == '/')
                            break :dblk std.fmt.bufPrint(&pb, "~{s}", .{cwd[h.len..]}) catch cwd;
                        break :dblk cwd;
                    } else cwd;
                    put(buf, &len, &visible, nonprint, &truncated, disp);
                } else {
                    // \W: basename, or ~ for home, or / for root
                    if (home != null and std.mem.eql(u8, cwd, home.?)) {
                        put(buf, &len, &visible, nonprint, &truncated, "~");
                    } else if (std.mem.eql(u8, cwd, "/")) {
                        put(buf, &len, &visible, nonprint, &truncated, "/");
                    } else {
                        const base = std.fs.path.basename(cwd);
                        put(buf, &len, &visible, nonprint, &truncated, if (base.len == 0) cwd else base);
                    }
                }
            },
            '$' => put(buf, &len, &visible, nonprint, &truncated, if (compat.posix.geteuid() == 0) "#" else "$"),
            'e' => put(buf, &len, &visible, nonprint, &truncated, "\x1b"),
            'a' => put(buf, &len, &visible, nonprint, &truncated, "\x07"),
            's' => put(buf, &len, &visible, nonprint, &truncated, "zish"),
            else => {
                // unknown escape: emit backslash + char literally
                var eb: [2]u8 = .{ '\\', e };
                put(buf, &len, &visible, nonprint, &truncated, eb[0..2]);
            },
        }
    }

    if (truncated) {
        if (np_start) |s| len = s;
    }

    return .{ .slice = buf[0..len], .visible_len = visible };
}

fn ps1Time(out: *[16]u8) []const u8 {
    const secs: u64 = @intCast(@max(0, compat.timestamp()));
    const day_secs = secs % 86400;
    const h = day_secs / 3600;
    const m = (day_secs % 3600) / 60;
    const s = day_secs % 60;
    return std.fmt.bufPrint(out, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, s }) catch "";
}

fn ps1Date(out: *[32]u8) []const u8 {
    const secs: i64 = compat.timestamp();
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, secs)) };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const wdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const wday = wdays[@intCast(ed.day % 7)]; // epoch day 0 = 1970-01-01 = Thursday
    const mon = months[@intFromEnum(md.month) - 1];
    return std.fmt.bufPrint(out, "{s} {s} {d:0>2}", .{ wday, mon, md.day_index + 1 }) catch "";
}

pub fn buildPrompt(self: *Shell, buf: *[PROMPT_BUF_SIZE]u8) PromptInfo {
    // Custom PS1 overrides the built-in prompt when set (shell var or env).
    if (self.variables.get("PS1") orelse (posix.getenv("PS1"))) |ps1| {
        if (ps1.len > 0) return expandPS1(self.allocator, ps1, buf);
    }

    // get mode indicator
    const mode_str = self.vi.modeIndicatorColored();

    // get user
    const user = compat.getEnvVarOwned(self.allocator, "USER") catch "?";
    defer if (!std.mem.eql(u8, user, "?")) self.allocator.free(user);

    // get hostname
    var hostname_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = posix.gethostname(&hostname_buf) catch "localhost";

    // get cwd
    var cwd_buf: [256]u8 = undefined;
    const cwd = posix.getcwd(&cwd_buf) catch "?";

    // simplify home path
    const home = compat.getEnvVarOwned(self.allocator, "HOME") catch null;
    defer if (home) |h| self.allocator.free(h);

    var path_buf: [256]u8 = undefined;
    const display_path = if (home) |h| blk: {
        if (std.mem.startsWith(u8, cwd, h)) {
            if (std.mem.eql(u8, cwd, h)) {
                break :blk "~";
            } else {
                break :blk std.fmt.bufPrint(&path_buf, "~{s}", .{cwd[h.len..]}) catch cwd;
            }
        }
        break :blk cwd;
    } else cwd;

    // color codes
    const green = "\x1b[32m"; // user@host
    const cyan = "\x1b[36m"; // path
    const red = "\x1b[31m"; // error
    const yellow = "\x1b[33m"; // git branch
    const reset = "\x1b[0m";

    // get git branch (fast — reads .git/HEAD directly)
    var branch_buf: [64]u8 = undefined;
    const branch_str = blk: {
        const head = std.Io.Dir.cwd().openFile(compat.io(), ".git/HEAD", .{}) catch break :blk "";
        defer head.close(compat.io());
        var hbuf: [256]u8 = undefined;
        const n = compat.readAll(head, &hbuf) catch break :blk "";
        const content = std.mem.trim(u8, hbuf[0..n], " \t\r\n");
        if (std.mem.startsWith(u8, content, "ref: refs/heads/")) {
            const name = content[16..];
            const max_bytes = unicode.utf8FloorBoundary(name, @min(name.len, 48));
            const trunc = unicode.truncatePrefix(name[0..max_bytes], 30);
            break :blk std.fmt.bufPrint(&branch_buf, " {s}({s}){s}", .{ yellow, name[0..trunc.byte_len], reset }) catch "";
        }
        break :blk "";
    };

    // exit code indicator
    var exit_buf: [32]u8 = undefined;
    const exit_str = if (self.last_exit_code != 0)
        std.fmt.bufPrint(&exit_buf, " {s}[{d}]{s}", .{ red, self.last_exit_code, reset }) catch ""
    else
        "";

    // format: [M] user@host path (branch) [exit] $
    const len = std.fmt.bufPrint(buf, "{s} {s}{s}@{s}{s} {s}{s}{s}{s}{s} $ ", .{
        mode_str,
        green, user, hostname, reset,
        cyan, display_path, reset,
        branch_str,
        exit_str,
    }) catch return .{ .slice = "$ ", .visible_len = 2 };

    // Calculate visible column width by stripping ANSI escapes and summing
    // Unicode display widths.
    const formatted = buf[0..len.len];
    const visible: u16 = advanceVisibleWidth(0, formatted);

    return .{
        .slice = formatted,
        .visible_len = visible,
    };
}

test "expandPS1 computes Unicode display width accurately" {
    var buf: [PROMPT_BUF_SIZE]u8 = undefined;

    const p1 = expandPS1(std.testing.allocator, "\\[\\e[32m\\]ไทย❯ \\[\\e[0m\\]", &buf);
    try std.testing.expectEqual(@as(u16, 5), p1.visible_len);

    const p2 = expandPS1(std.testing.allocator, "กี้> ", &buf);
    try std.testing.expectEqual(@as(u16, 3), p2.visible_len);

    const p3 = expandPS1(std.testing.allocator, "中> ", &buf);
    try std.testing.expectEqual(@as(u16, 4), p3.visible_len);

    const p4 = expandPS1(std.testing.allocator, "\x1b[32mไทย> \x1b[0m", &buf);
    try std.testing.expectEqual(@as(u16, 5), p4.visible_len);

    const p5 = expandPS1(std.testing.allocator, "line1\\n> ", &buf);
    try std.testing.expectEqual(@as(u16, 2), p5.visible_len);

    const p6 = expandPS1(std.testing.allocator, "\n\x1b[1;37muser\x1b[0m\n\x1b[1;32m❯\x1b[0m ", &buf);
    try std.testing.expectEqual(@as(u16, 2), p6.visible_len);

    const esc = "\x1b[38;5;208m";
    var long_ps1_buf: [esc.len * 30 + 5]u8 = undefined;
    var off: usize = 0;
    for (0..30) |_| {
        @memcpy(long_ps1_buf[off .. off + esc.len], esc);
        off += esc.len;
    }
    @memcpy(long_ps1_buf[off..], "ok\n> ");
    const p7 = expandPS1(std.testing.allocator, &long_ps1_buf, &buf);
    try std.testing.expect(p7.slice.len > 300);
    try std.testing.expect(std.mem.endsWith(u8, p7.slice, "ok\n> "));
    try std.testing.expectEqual(@as(u16, 2), p7.visible_len);

    // Tab stops expand to next multiple of 8.
    const p8 = expandPS1(std.testing.allocator, "ab\t> ", &buf);
    try std.testing.expectEqual(@as(u16, 10), p8.visible_len);

    // Buffer cap never splits an ANSI escape sequence or drops a wide char for later ASCII.
    var cap_ps1: [PROMPT_BUF_SIZE + 16]u8 = undefined;
    @memset(cap_ps1[0 .. PROMPT_BUF_SIZE - 2], 'a');
    @memcpy(cap_ps1[PROMPT_BUF_SIZE - 2 .. PROMPT_BUF_SIZE + 5], "\x1b[31m!x");
    const p9 = expandPS1(std.testing.allocator, cap_ps1[0 .. PROMPT_BUF_SIZE + 5], &buf);
    try std.testing.expectEqual(@as(usize, PROMPT_BUF_SIZE - 2), p9.slice.len);

    var wide_cap: [PROMPT_BUF_SIZE + 4]u8 = undefined;
    @memset(wide_cap[0 .. PROMPT_BUF_SIZE - 2], 'a');
    @memcpy(wide_cap[PROMPT_BUF_SIZE - 2 .. PROMPT_BUF_SIZE + 1], "中");
    wide_cap[PROMPT_BUF_SIZE + 1] = 'Z';
    const p10 = expandPS1(std.testing.allocator, wide_cap[0 .. PROMPT_BUF_SIZE + 2], &buf);
    try std.testing.expectEqual(@as(usize, PROMPT_BUF_SIZE - 2), p10.slice.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(p10.slice));
}
