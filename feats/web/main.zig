//! web — web search + readable page fetch from the shell, so an agent (or you)
//! can check instead of guess.
//!
//!   web search [-l lang] <query...>   # top results: title / url / snippet
//!   web fetch <url>                   # the page as clean, bounded text (tags stripped)
//!   web get <url>                     # alias for fetch
//!
//! Search backends (documented APIs only, no anti-bot scraping):
//!   1. ZISH_WEB_SEARCH="https://searx.example/search?q={q}&format=json"  (SearXNG JSON or HTML/text)
//!   2. BRAVE_API_KEY=...  (Brave Search REST API)
//!   3. Keyless default: Wikimedia REST Search API (ZISH_WEB_LANG or en,fi) with
//!      DuckDuckGo Instant Answer JSON API fallback.
//!
//! Network is curl (execed), so it inherits the shell's proxy/DNS. Output is
//! bounded (ZISH_WEB_MAX bytes, default 20000), so the caller gets the gist, not
//! a multi-megabyte dump.

const std = @import("std");
const linux = std.os.linux;
const alloc = std.heap.page_allocator;
// Shared feat primitives. Zig confines imports to the root file's own
// directory, so this feat dir carries a `lib/feat.zig` symlink to
// ../lib/feat.zig. build.zig is the only thing that compiles this file —
// including whether it links libc.
const feat = @import("lib/feat.zig");

const UA = "zish-web/1 (https://rotko.net)";
const FETCH_CAP = 4 * 1024 * 1024; // read cap from curl
const DEFAULT_MAX = 20000; // bytes of text handed back
const MAX_RESULTS = 8;
const MIN_MAIN_CONTENT_LEN = 200;

fn writeFd(fd: i32, b: []const u8) void {
    var off: usize = 0;
    while (off < b.len) {
        const n: isize = @bitCast(linux.write(fd, b.ptr + off, b.len - off));
        if (n <= 0) return;
        off += @intCast(n);
    }
}
fn out(b: []const u8) void {
    writeFd(1, b);
}
fn warn(b: []const u8) void {
    writeFd(2, b);
}

fn webMax(init: std.process.Init) usize {
    const v = feat.env(init.arena.allocator(), init.io, "ZISH_WEB_MAX") orelse return DEFAULT_MAX;
    return std.fmt.parseInt(usize, v, 10) catch DEFAULT_MAX;
}

// --- curl fetch (fork+exec /usr/bin/env curl, capture stdout) ----------------

fn curlGet(init: std.process.Init, url: []const u8) ?[]u8 {
    return curlGetWithHeaders(init, url, &.{});
}

fn curlGetWithHeaders(init: std.process.Init, url: []const u8, headers: []const []const u8) ?[]u8 {
    var argv: [24]?[*:0]const u8 = undefined;
    var held: [24][]u8 = undefined;
    var nh: usize = 0;
    var n: usize = 0;
    defer for (held[0..nh]) |h| alloc.free(h);
    const push = struct {
        fn z(s: []const u8, h: [][]u8, nhp: *usize, av: []?[*:0]const u8, np: *usize) bool {
            if (np.* + 1 >= av.len or nhp.* >= h.len) return false;
            const dz = alloc.dupeSentinel(u8, s, 0) catch return false;
            h[nhp.*] = dz;
            nhp.* += 1;
            av[np.*] = dz.ptr;
            np.* += 1;
            return true;
        }
    }.z;
    const timeout = feat.env(init.arena.allocator(), init.io, "ZISH_WEB_TIMEOUT") orelse "20";
    for ([_][]const u8{ "env", "curl", "-sL", "--max-time", timeout, "-A", UA }) |a| {
        if (!push(a, &held, &nh, &argv, &n)) return null;
    }
    for (headers) |hdr| {
        if (!push("-H", &held, &nh, &argv, &n)) return null;
        if (!push(hdr, &held, &nh, &argv, &n)) return null;
    }
    if (!push(url, &held, &nh, &argv, &n)) return null;
    argv[n] = null;
    const argvz: [*:null]const ?[*:0]const u8 = argv[0..n :null];

    var fds: [2]i32 = undefined;
    if (@as(isize, @bitCast(linux.pipe2(&fds, .{}))) < 0) return null;
    const pid: isize = @bitCast(linux.fork());
    if (pid < 0) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return null;
    }
    if (pid == 0) {
        _ = linux.close(fds[0]);
        _ = linux.dup2(fds[1], 1);
        _ = linux.close(fds[1]);
        // the inherited environment block, handed to us by the startup (envp)
        _ = linux.execve("/usr/bin/env", argvz, init.minimal.environ.block.slice.ptr);
        linux.exit(127);
    }
    _ = linux.close(fds[1]);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var tmp: [65536]u8 = undefined;
    while (buf.items.len < FETCH_CAP) {
        const r: isize = @bitCast(linux.read(fds[0], &tmp, tmp.len));
        if (r <= 0) break;
        buf.appendSlice(alloc, tmp[0..@intCast(r)]) catch break;
    }
    _ = linux.close(fds[0]);
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(pid), @ptrCast(&status), 0);
    // A failed fetch is not an empty page: fail closed instead of returning partial bytes.
    if (!std.posix.W.IFEXITED(status) or std.posix.W.EXITSTATUS(status) != 0) return null;
    return buf.toOwnedSlice(alloc) catch null;
}

// --- text & HTML transforms --------------------------------------------------

fn urlEncode(o: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    for (s) |c| {
        const unreserved = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            o.append(alloc, c) catch {};
        } else {
            var b: [3]u8 = undefined;
            _ = std.fmt.bufPrint(&b, "%{X:0>2}", .{c}) catch continue;
            o.appendSlice(alloc, &b) catch {};
        }
    }
}

fn decodeEntities(s: []const u8) []u8 {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            const rest = s[i..];
            const Ent = struct { k: []const u8, v: []const u8 };
            const ents = [_]Ent{
                .{ .k = "&amp;", .v = "&" },     .{ .k = "&lt;", .v = "<" },
                .{ .k = "&gt;", .v = ">" },      .{ .k = "&quot;", .v = "\"" },
                .{ .k = "&apos;", .v = "'" },    .{ .k = "&#39;", .v = "'" },
                .{ .k = "&#x27;", .v = "'" },    .{ .k = "&nbsp;", .v = " " },
                .{ .k = "&mdash;", .v = "—" },   .{ .k = "&ndash;", .v = "-" },
                .{ .k = "&hellip;", .v = "…" },  .{ .k = "&laquo;", .v = "«" },
                .{ .k = "&raquo;", .v = "»" },   .{ .k = "&lsquo;", .v = "‘" },
                .{ .k = "&rsquo;", .v = "’" },   .{ .k = "&ldquo;", .v = "“" },
                .{ .k = "&rdquo;", .v = "”" },
            };
            var matched = false;
            for (ents) |e| {
                if (std.mem.startsWith(u8, rest, e.k)) {
                    o.appendSlice(alloc, e.v) catch {};
                    i += e.k.len;
                    matched = true;
                    break;
                }
            }
            // generic numeric entity: &#NN; or &#xHH;
            if (!matched and std.mem.startsWith(u8, rest, "&#")) {
                var j: usize = 2;
                const hex = j < rest.len and (rest[j] == 'x' or rest[j] == 'X');
                if (hex) j += 1;
                const ds = j;
                while (j < rest.len and rest[j] != ';' and j < ds + 8) : (j += 1) {}
                if (j < rest.len and rest[j] == ';' and j > ds) {
                    const cp = std.fmt.parseInt(u21, rest[ds..j], if (hex) 16 else 10) catch 0;
                    var ub: [4]u8 = undefined;
                    const ln = std.unicode.utf8Encode(cp, &ub) catch 0;
                    if (ln > 0) {
                        o.appendSlice(alloc, ub[0..ln]) catch {};
                        i += j + 1;
                        matched = true;
                    }
                }
            }
            if (!matched) {
                o.append(alloc, s[i]) catch {};
                i += 1;
            }
        } else {
            o.append(alloc, s[i]) catch {};
            i += 1;
        }
    }
    return o.toOwnedSlice(alloc) catch dupe(s);
}

fn dupe(s: []const u8) []u8 {
    return alloc.dupe(u8, s) catch @constCast(s[0..0]);
}

/// O(needle.len) case-insensitive prefix match at `hay[start..]`.
fn startsWithCI(hay: []const u8, start: usize, needle: []const u8) bool {
    if (start + needle.len > hay.len) return false;
    return std.ascii.eqlIgnoreCase(hay[start .. start + needle.len], needle);
}

fn isTagDelim(c: u8) bool {
    return c == '>' or c == '/' or c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// O(tag.len) match of `<tag` or `</tag` followed by a tag delimiter (or EOF),
/// preventing `<header` from matching `<head`.
fn startsWithTagCI(hay: []const u8, start: usize, tag: []const u8) bool {
    if (!startsWithCI(hay, start, tag)) return false;
    const after = start + tag.len;
    if (after >= hay.len) return true;
    return isTagDelim(hay[after]);
}

/// Case-insensitive find of `needle` in `hay` from `start`.
fn findCI(hay: []const u8, needle: []const u8, start: usize) ?usize {
    if (needle.len == 0 or start >= hay.len or start + needle.len > hay.len) return null;
    var i = start;
    const end = hay.len - needle.len;
    while (i <= end) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Advance past the closing `>` of an HTML tag starting at `html[start] == '<'`,
/// respecting single- and double-quoted attribute values (e.g. Wikipedia `data-mw='...<br>...'`).
fn findTagEnd(html: []const u8, start: usize) ?usize {
    var i = start + 1;
    var quote: u8 = 0;
    while (i < html.len) : (i += 1) {
        const c = html[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return null;
}

/// Advance past a paired element starting at `html[start]` (`<name ...>...</name>`).
/// For raw-text tags (`script`, `style`), stop at the first closing tag. For
/// structural tags, track nesting depth so inner tags don't end the skip early.
fn skipPairedElement(html: []const u8, start: usize, name: []const u8, raw_text: bool) usize {
    const open_end = findTagEnd(html, start) orelse return html.len;
    // Self-closing tag like <svg ... />
    if (open_end > start and html[open_end - 1] == '/') return open_end + 1;

    var open_buf: [24]u8 = undefined;
    var close_buf: [24]u8 = undefined;
    const open_tok = std.fmt.bufPrint(&open_buf, "<{s}", .{name}) catch return open_end + 1;
    const close_tok = std.fmt.bufPrint(&close_buf, "</{s}", .{name}) catch return open_end + 1;

    if (raw_text) {
        var pos = open_end + 1;
        while (findCI(html, close_tok, pos)) |c| {
            if (startsWithTagCI(html, c, close_tok)) {
                return (std.mem.indexOfScalarPos(u8, html, c, '>') orelse return html.len) + 1;
            }
            pos = c + close_tok.len;
        }
        return html.len;
    }

    var depth: usize = 1;
    var i = open_end + 1;
    while (i < html.len) : (i += 1) {
        if (html[i] != '<') continue;
        if (startsWithTagCI(html, i, close_tok)) {
            const gt = findTagEnd(html, i) orelse return html.len;
            depth -= 1;
            if (depth == 0) return gt + 1;
            i = gt;
        } else if (startsWithTagCI(html, i, open_tok)) {
            const gt = findTagEnd(html, i) orelse return html.len;
            if (!(gt > i and html[gt - 1] == '/')) depth += 1;
            i = gt;
        }
    }
    return html.len;
}

/// Prefer the page's main content slice when clearly marked and substantial.
fn narrowMainContent(html: []const u8) []const u8 {
    // 1. Wikipedia article body (`id="mw-content-text"`).
    if (findCI(html, "id=\"mw-content-text\"", 0) orelse findCI(html, "id='mw-content-text'", 0)) |at| {
        const start = if (findTagEnd(html, at)) |gt| gt + 1 else at;
        var end = html.len;
        if (findCI(html, "id=\"catlinks\"", start) orelse findCI(html, "id='catlinks'", start)) |cl| {
            if (cl > start and cl < end) end = cl;
        }
        if (findCI(html, "<footer", start)) |ft| {
            if (ft > start and ft < end) end = ft;
        }
        if (end > start and end - start >= MIN_MAIN_CONTENT_LEN) return html[start..end];
    }

    // 2. `<main>...</main>`
    if (findTagRegion(html, "main")) |region| {
        if (region.len >= MIN_MAIN_CONTENT_LEN) return region;
    }

    // 3. `<article>...</article>`
    if (findTagRegion(html, "article")) |region| {
        if (region.len >= MIN_MAIN_CONTENT_LEN) return region;
    }

    return html;
}

fn findTagRegion(html: []const u8, name: []const u8) ?[]const u8 {
    var open_buf: [24]u8 = undefined;
    const open_tok = std.fmt.bufPrint(&open_buf, "<{s}", .{name}) catch return null;
    var pos: usize = 0;
    while (findCI(html, open_tok, pos)) |at| {
        if (startsWithTagCI(html, at, open_tok)) {
            const gt = findTagEnd(html, at) orelse return null;
            const end = skipPairedElement(html, at, name, false);
            return if (end > gt + 1) html[gt + 1 .. end] else null;
        }
        pos = at + open_tok.len;
    }
    return null;
}

/// Strip HTML to readable text: narrow to main content if marked, drop
/// boilerplate/script/style/comment spans, turn block-closers into newlines,
/// remove remaining tags, decode entities, and collapse whitespace.
fn htmlToText(raw_html: []const u8) []u8 {
    const html = narrowMainContent(raw_html);
    var s: std.ArrayListUnmanaged(u8) = .empty;
    defer s.deinit(alloc);
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] == '<') {
            // Skip HTML comments <!-- ... -->
            if (startsWithCI(html, i, "<!--")) {
                if (std.mem.indexOfPos(u8, html, i + 4, "-->")) |e| {
                    i = e + 3;
                    continue;
                } else break;
            }
            // Skip raw-text non-content elements wholesale
            if (startsWithTagCI(html, i, "<script")) {
                i = skipPairedElement(html, i, "script", true);
                continue;
            }
            if (startsWithTagCI(html, i, "<style")) {
                i = skipPairedElement(html, i, "style", true);
                continue;
            }
            // Skip boilerplate structural chrome wholesale
            const skip_tags = [_][]const u8{ "noscript", "svg", "nav", "header", "footer", "aside", "template", "form" };
            var skipped = false;
            var open_buf: [24]u8 = undefined;
            for (skip_tags) |tag| {
                const open_tok = std.fmt.bufPrint(&open_buf, "<{s}", .{tag}) catch continue;
                if (startsWithTagCI(html, i, open_tok)) {
                    i = skipPairedElement(html, i, tag, false);
                    skipped = true;
                    break;
                }
            }
            if (skipped) continue;

            // Block boundaries → newline
            const blocks = [_][]const u8{
                "</p",      "<br",      "</div",    "</li",    "</tr",
                "</h1",     "</h2",     "</h3",     "</h4",    "</h5",
                "</h6",     "</section", "</article", "</blockquote",
                "</pre",    "</dd",     "</dt",
            };
            for (blocks) |b| {
                if (startsWithTagCI(html, i, b)) {
                    s.append(alloc, '\n') catch {};
                    break;
                }
            }
            // Drop the tag (quote-aware so '>' inside attributes like data-mw='...<br>...' doesn't leak)
            if (findTagEnd(html, i)) |e| {
                i = e + 1;
            } else break;
        } else {
            s.append(alloc, html[i]) catch {};
            i += 1;
        }
    }
    const decoded = decodeEntities(s.items);
    defer alloc.free(decoded);
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var spaces: usize = 0;
    var newlines: usize = 0;
    for (decoded) |c| {
        if (c == '\n') {
            newlines += 1;
            spaces = 0;
        } else if (c == ' ' or c == '\t' or c == '\r') {
            spaces += 1;
        } else {
            if (newlines > 0) {
                o.appendSlice(alloc, if (newlines >= 2) "\n\n" else "\n") catch {};
                newlines = 0;
            } else if (spaces > 0 and o.items.len > 0) {
                o.append(alloc, ' ') catch {};
            }
            spaces = 0;
            o.append(alloc, c) catch {};
        }
    }
    return o.toOwnedSlice(alloc) catch dupe(decoded);
}

fn boundText(init: std.process.Init, t: []const u8) []const u8 {
    const max = webMax(init);
    return if (t.len > max) t[0..max] else t;
}

// --- minimal JSON helpers for documented search APIs -------------------------

fn jsonSkipWs(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and (s[j] == ' ' or s[j] == '\t' or s[j] == '\n' or s[j] == '\r')) j += 1;
    return j;
}

fn jsonStringEnd(s: []const u8, i: usize) ?usize {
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

fn jsonValueEnd(s: []const u8, i: usize) ?usize {
    const start = jsonSkipWs(s, i);
    if (start >= s.len) return null;
    switch (s[start]) {
        '"' => return jsonStringEnd(s, start),
        '{', '[' => {
            const open = s[start];
            const close: u8 = if (open == '{') '}' else ']';
            var depth: usize = 0;
            var j = start;
            while (j < s.len) {
                const c = s[j];
                if (c == '"') {
                    j = jsonStringEnd(s, j) orelse return null;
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

fn jsonObjectMember(s: []const u8, key: []const u8) ?[]const u8 {
    var j = jsonSkipWs(s, 0);
    if (j >= s.len or s[j] != '{') return null;
    j += 1;
    while (j < s.len) {
        j = jsonSkipWs(s, j);
        if (j >= s.len or s[j] == '}') return null;
        if (s[j] != '"') return null;
        const ke = jsonStringEnd(s, j) orelse return null;
        const this_key = s[j + 1 .. ke - 1];
        j = jsonSkipWs(s, ke);
        if (j >= s.len or s[j] != ':') return null;
        j = jsonSkipWs(s, j + 1);
        const ve = jsonValueEnd(s, j) orelse return null;
        if (std.mem.eql(u8, this_key, key)) return s[j..ve];
        j = jsonSkipWs(s, ve);
        if (j < s.len and s[j] == ',') j += 1 else return null;
    }
    return null;
}

fn jsonUnescape(v: []const u8) []u8 {
    if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"') return dupe(v);
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var j: usize = 1;
    const end = v.len - 1;
    while (j < end) {
        if (v[j] == '\\' and j + 1 < end) {
            j += 1;
            switch (v[j]) {
                'n' => {
                    o.append(alloc, '\n') catch {};
                    j += 1;
                },
                't' => {
                    o.append(alloc, '\t') catch {};
                    j += 1;
                },
                'r' => {
                    o.append(alloc, '\r') catch {};
                    j += 1;
                },
                'b' => {
                    o.append(alloc, 0x08) catch {};
                    j += 1;
                },
                'f' => {
                    o.append(alloc, 0x0C) catch {};
                    j += 1;
                },
                'u' => {
                    if (j + 5 <= end) {
                        const unit = std.fmt.parseInt(u16, v[j + 1 .. j + 5], 16) catch {
                            o.append(alloc, 'u') catch {};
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
                        if (ln > 0) o.appendSlice(alloc, ub[0..ln]) catch {};
                    } else {
                        o.append(alloc, 'u') catch {};
                        j += 1;
                    }
                },
                else => {
                    o.append(alloc, v[j]) catch {};
                    j += 1;
                },
            }
        } else {
            o.append(alloc, v[j]) catch {};
            j += 1;
        }
    }
    return o.toOwnedSlice(alloc) catch dupe("");
}

fn jsonStringField(obj: []const u8, key: []const u8) ?[]u8 {
    const raw = jsonObjectMember(obj, key) orelse return null;
    if (raw.len < 2 or raw[0] != '"') return null;
    return jsonUnescape(raw);
}

const SearchFormatted = struct {
    text: []u8,
    count: usize,
};

fn appendResult(o: *std.ArrayListUnmanaged(u8), count: usize, title: []const u8, url: []const u8, snippet: []const u8) void {
    var nb: [16]u8 = undefined;
    o.appendSlice(alloc, std.fmt.bufPrint(&nb, "{d}. ", .{count}) catch "- ") catch {};
    o.appendSlice(alloc, std.mem.trim(u8, title, " \n\r\t")) catch {};
    o.appendSlice(alloc, "\n   ") catch {};
    o.appendSlice(alloc, std.mem.trim(u8, url, " \n\r\t")) catch {};
    const st = std.mem.trim(u8, snippet, " \n\r\t");
    if (st.len > 0) {
        o.appendSlice(alloc, "\n   ") catch {};
        o.appendSlice(alloc, if (st.len > 300) st[0..300] else st) catch {};
    }
    o.appendSlice(alloc, "\n\n") catch {};
}

fn formatWikimediaPagesAlloc(body: []const u8, lang: []const u8) SearchFormatted {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var count: usize = 0;
    const pages = jsonObjectMember(body, "pages") orelse return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = 0 };
    var j = jsonSkipWs(pages, 0);
    if (j >= pages.len or pages[j] != '[') return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = 0 };
    j += 1;
    while (j < pages.len and count < MAX_RESULTS) {
        j = jsonSkipWs(pages, j);
        if (j >= pages.len or pages[j] == ']') break;
        const ve = jsonValueEnd(pages, j) orelse break;
        const obj = pages[j..ve];
        j = jsonSkipWs(pages, ve);
        if (j < pages.len and pages[j] == ',') j += 1;

        const key = jsonStringField(obj, "key") orelse continue;
        defer alloc.free(key);
        const title = jsonStringField(obj, "title") orelse dupe(key);
        defer alloc.free(title);
        const desc = jsonStringField(obj, "description");
        defer if (desc) |d| alloc.free(d);
        const excerpt_raw = jsonStringField(obj, "excerpt");
        defer if (excerpt_raw) |e| alloc.free(e);

        var url_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer url_buf.deinit(alloc);
        url_buf.appendSlice(alloc, "https://") catch {};
        url_buf.appendSlice(alloc, lang) catch {};
        url_buf.appendSlice(alloc, ".wikipedia.org/wiki/") catch {};
        url_buf.appendSlice(alloc, key) catch {};

        var snip_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer snip_buf.deinit(alloc);
        if (desc) |d| {
            const dt = std.mem.trim(u8, d, " \n\r\t");
            if (dt.len > 0) snip_buf.appendSlice(alloc, dt) catch {};
        }
        if (excerpt_raw) |er| {
            const ex = htmlToText(er);
            defer alloc.free(ex);
            const et = std.mem.trim(u8, ex, " \n\r\t");
            if (et.len > 0) {
                if (snip_buf.items.len > 0) snip_buf.appendSlice(alloc, " — ") catch {};
                snip_buf.appendSlice(alloc, et) catch {};
            }
        }

        count += 1;
        appendResult(&o, count, title, url_buf.items, snip_buf.items);
    }
    return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = count };
}

fn findResultsArray(body: []const u8) ?[]const u8 {
    // SearXNG top-level `results` array
    if (jsonObjectMember(body, "results")) |r| return r;
    // Brave Search API `web.results` array
    if (jsonObjectMember(body, "web")) |w| {
        if (jsonObjectMember(w, "results")) |r| return r;
    }
    return null;
}

fn formatGenericJsonResultsAlloc(body: []const u8) SearchFormatted {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var count: usize = 0;
    const arr = findResultsArray(body) orelse return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = 0 };
    var j = jsonSkipWs(arr, 0);
    if (j >= arr.len or arr[j] != '[') return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = 0 };
    j += 1;
    while (j < arr.len and count < MAX_RESULTS) {
        j = jsonSkipWs(arr, j);
        if (j >= arr.len or arr[j] == ']') break;
        const ve = jsonValueEnd(arr, j) orelse break;
        const obj = arr[j..ve];
        j = jsonSkipWs(arr, ve);
        if (j < arr.len and arr[j] == ',') j += 1;

        const url = jsonStringField(obj, "url") orelse continue;
        defer alloc.free(url);
        const title = jsonStringField(obj, "title") orelse dupe(url);
        defer alloc.free(title);
        const snip_raw = jsonStringField(obj, "content") orelse
            jsonStringField(obj, "snippet") orelse
            jsonStringField(obj, "description");
        defer if (snip_raw) |sr| alloc.free(sr);
        const snip_clean = if (snip_raw) |sr| htmlToText(sr) else dupe("");
        defer alloc.free(snip_clean);

        count += 1;
        appendResult(&o, count, title, url, snip_clean);
    }
    return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = count };
}

fn formatDdgInstantAnswerAlloc(body: []const u8) SearchFormatted {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var count: usize = 0;
    const abs_text = jsonStringField(body, "AbstractText");
    defer if (abs_text) |t| alloc.free(t);
    if (abs_text) |t| {
        const trimmed = std.mem.trim(u8, t, " \n\r\t");
        if (trimmed.len > 0) {
            const heading = jsonStringField(body, "Heading") orelse dupe("Summary");
            defer alloc.free(heading);
            const abs_url = jsonStringField(body, "AbstractURL") orelse dupe("");
            defer alloc.free(abs_url);
            count += 1;
            appendResult(&o, count, heading, abs_url, trimmed);
        }
    }
    if (jsonObjectMember(body, "RelatedTopics")) |arr| {
        var j = jsonSkipWs(arr, 0);
        if (j < arr.len and arr[j] == '[') {
            j += 1;
            while (j < arr.len and count < MAX_RESULTS) {
                j = jsonSkipWs(arr, j);
                if (j >= arr.len or arr[j] == ']') break;
                const ve = jsonValueEnd(arr, j) orelse break;
                const obj = arr[j..ve];
                j = jsonSkipWs(arr, ve);
                if (j < arr.len and arr[j] == ',') j += 1;

                const url = jsonStringField(obj, "FirstURL") orelse continue;
                defer alloc.free(url);
                const text = jsonStringField(obj, "Text") orelse continue;
                defer alloc.free(text);
                count += 1;
                appendResult(&o, count, text, url, "");
            }
        }
    }
    return .{ .text = o.toOwnedSlice(alloc) catch dupe(""), .count = count };
}

// --- verbs -------------------------------------------------------------------

fn doFetch(init: std.process.Init, url: []const u8) u8 {
    const html = curlGet(init, url) orelse {
        warn("web: fetch failed (curl error or timeout)\n");
        return 1;
    };
    defer alloc.free(html);
    const text = htmlToText(html);
    defer alloc.free(text);
    const b = boundText(init, text);
    out(b);
    if (b.len < text.len) out("\n\n… [truncated — raise ZISH_WEB_MAX or fetch a deeper link] …\n");
    out("\n");
    return 0;
}

fn doSearch(init: std.process.Init, lang_override: ?[]const u8, query: []const u8) u8 {
    // 1. Custom search backend via ZISH_WEB_SEARCH URL template.
    if (feat.env(init.arena.allocator(), init.io, "ZISH_WEB_SEARCH")) |tmpl| {
        var url: std.ArrayListUnmanaged(u8) = .empty;
        defer url.deinit(alloc);
        if (std.mem.indexOf(u8, tmpl, "{q}")) |at| {
            url.appendSlice(alloc, tmpl[0..at]) catch {};
            urlEncode(&url, query);
            url.appendSlice(alloc, tmpl[at + 3 ..]) catch {};
        } else {
            url.appendSlice(alloc, tmpl) catch {};
            urlEncode(&url, query);
        }
        const body = curlGet(init, url.items) orelse {
            warn("web: search backend fetch failed\n");
            return 1;
        };
        defer alloc.free(body);
        const trimmed = std.mem.trim(u8, body, " \n\r\t");
        if (trimmed.len > 0 and trimmed[0] == '{' and std.mem.indexOf(u8, trimmed, "\"results\"") != null) {
            const res = formatGenericJsonResultsAlloc(trimmed);
            defer alloc.free(res.text);
            if (res.count > 0) {
                out(boundText(init, res.text));
                return 0;
            }
        }
        const text = htmlToText(body);
        defer alloc.free(text);
        out(boundText(init, text));
        out("\n");
        return 0;
    }

    // 2. Official Brave Search REST API when BRAVE_API_KEY is configured.
    if (feat.env(init.arena.allocator(), init.io, "BRAVE_API_KEY")) |api_key| {
        if (api_key.len > 0) {
            var url: std.ArrayListUnmanaged(u8) = .empty;
            defer url.deinit(alloc);
            url.appendSlice(alloc, "https://api.search.brave.com/res/v1/web/search?q=") catch {};
            urlEncode(&url, query);
            url.appendSlice(alloc, "&count=8") catch {};
            const auth_hdr = std.fmt.allocPrint(alloc, "X-Subscription-Token: {s}", .{api_key}) catch null;
            defer if (auth_hdr) |h| alloc.free(h);
            if (auth_hdr) |h| {
                const hdrs = [_][]const u8{ "Accept: application/json", h };
                if (curlGetWithHeaders(init, url.items, &hdrs)) |body| {
                    defer alloc.free(body);
                    const res = formatGenericJsonResultsAlloc(body);
                    defer alloc.free(res.text);
                    if (res.count > 0) {
                        out(boundText(init, res.text));
                        return 0;
                    }
                }
            }
        }
    }

    // 3. Default keyless search: Wikimedia REST Search API (en, then fi).
    var langs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer langs.deinit(alloc);
    if (lang_override) |l| {
        langs.append(alloc, l) catch {};
    } else if (feat.env(init.arena.allocator(), init.io, "ZISH_WEB_LANG")) |env_langs| {
        var it = std.mem.splitScalar(u8, env_langs, ',');
        while (it.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \t");
            if (l.len > 0) langs.append(alloc, l) catch {};
        }
    }
    if (langs.items.len == 0) {
        langs.append(alloc, "en") catch {};
        langs.append(alloc, "fi") catch {};
    }

    for (langs.items) |lang| {
        var url: std.ArrayListUnmanaged(u8) = .empty;
        defer url.deinit(alloc);
        url.appendSlice(alloc, "https://api.wikimedia.org/core/v1/wikipedia/") catch {};
        url.appendSlice(alloc, lang) catch {};
        url.appendSlice(alloc, "/search/page?q=") catch {};
        urlEncode(&url, query);
        url.appendSlice(alloc, "&limit=8") catch {};
        const body = curlGet(init, url.items) orelse continue;
        defer alloc.free(body);
        const res = formatWikimediaPagesAlloc(body, lang);
        defer alloc.free(res.text);
        if (res.count > 0) {
            out(boundText(init, res.text));
            return 0;
        }
    }

    // 4. Fallback: DuckDuckGo Instant Answer JSON API (documented keyless endpoint).
    {
        var url: std.ArrayListUnmanaged(u8) = .empty;
        defer url.deinit(alloc);
        url.appendSlice(alloc, "https://api.duckduckgo.com/?q=") catch {};
        urlEncode(&url, query);
        url.appendSlice(alloc, "&format=json&no_html=1&skip_disambig=1") catch {};
        if (curlGet(init, url.items)) |body| {
            defer alloc.free(body);
            const res = formatDdgInstantAnswerAlloc(body);
            defer alloc.free(res.text);
            if (res.count > 0) {
                out(boundText(init, res.text));
                return 0;
            }
        }
    }

    warn("web: no results parsed (try 'web search -l <lang> <query>', 'web fetch <url>', or set ZISH_WEB_SEARCH / BRAVE_API_KEY)\n");
    return 1;
}

fn parseSearchArgs(it: *std.process.Args.Iterator, first: ?[]const u8) struct { lang: ?[]const u8, query: []u8 } {
    var lang: ?[]const u8 = null;
    var q: std.ArrayListUnmanaged(u8) = .empty;
    var cur = first;
    while (cur) |w| : (cur = it.next()) {
        if (q.items.len == 0 and (std.mem.eql(u8, w, "-l") or std.mem.eql(u8, w, "--lang"))) {
            lang = it.next();
            continue;
        }
        if (q.items.len == 0 and std.mem.startsWith(u8, w, "--lang=")) {
            lang = w["--lang=".len..];
            continue;
        }
        if (q.items.len > 0) q.append(alloc, ' ') catch {};
        q.appendSlice(alloc, w) catch {};
    }
    return .{ .lang = lang, .query = q.toOwnedSlice(alloc) catch dupe("") };
}

pub fn main(init: std.process.Init) u8 {
    feat.restoreSigpipe();

    var it = init.minimal.args.iterate();
    _ = it.next(); // argv0
    const verb = it.next() orelse {
        warn("usage: web search <query> | web fetch <url>\n");
        return 2;
    };
    if (std.mem.eql(u8, verb, "-h") or std.mem.eql(u8, verb, "--help")) {
        out("usage: web search [-l lang] <query> | web fetch <url>\n");
        return 0;
    }
    if (std.mem.eql(u8, verb, "fetch") or std.mem.eql(u8, verb, "get")) {
        const url = it.next() orelse {
            warn("web: fetch needs a URL\n");
            return 2;
        };
        return doFetch(init, url);
    }
    if (std.mem.eql(u8, verb, "search") or std.mem.eql(u8, verb, "s")) {
        const parsed = parseSearchArgs(&it, it.next());
        defer alloc.free(parsed.query);
        if (parsed.query.len == 0) {
            warn("web: search needs a query\n");
            return 2;
        }
        return doSearch(init, parsed.lang, parsed.query);
    }
    // bare `web [-l lang] <query...>` → search
    const parsed = parseSearchArgs(&it, verb);
    defer alloc.free(parsed.query);
    if (parsed.query.len == 0) {
        warn("web: search needs a query\n");
        return 2;
    }
    return doSearch(init, parsed.lang, parsed.query);
}

// --- unit tests --------------------------------------------------------------

test "startsWithCI and startsWithTagCI" {
    try std.testing.expect(startsWithCI("Hello World", 0, "hello"));
    try std.testing.expect(startsWithCI("x<SCRIPT>", 1, "<script"));
    try std.testing.expect(!startsWithCI("hi", 0, "hello"));
    try std.testing.expect(startsWithTagCI("<header class='x'>", 0, "<header"));
    try std.testing.expect(!startsWithTagCI("<header class='x'>", 0, "<head"));
    try std.testing.expect(startsWithTagCI("</script>", 0, "</script"));
}

test "htmlToText strips chrome and narrows mw-content-text" {
    const html =
        \\<html><head><title>Nav</title></head><body>
        \\<nav><a href="/">Sidebar</a></nav>
        \\<!-- hidden comment -->
        \\<div id="mw-content-text"><p>Risto Ryti oli Suomen presidentti 1940&ndash;1944.</p>
        \\<script>var bad = 1;</script><style>.x{color:red}</style>
        \\<p>H&auml;net valittiin poikkeuslailla. Lis&auml;ksi t&auml;m&auml; osio on riitt&auml;v&auml;n pitk&auml; jotta p&auml;&auml;sis&auml;lt&ouml;valinta aktivoituu luotettavasti artikkelissa.</p>
        \\<aside>Related junk</aside></div>
        \\<div id="catlinks">Category links should be excluded</div>
        \\<footer>Footer text</footer></body></html>
    ;
    const text = htmlToText(html);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Risto Ryti oli Suomen presidentti 1940-1944.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Sidebar") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "hidden comment") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "var bad") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Related junk") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Category links") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Footer text") == null);
}

test "htmlToText ignores '>' inside quoted attributes" {
    const html = "<span data-mw='{\"a\":\"x<br>y\"}'>Clean text</span>";
    const text = htmlToText(html);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Clean text", text);
}

test "htmlToText stays linear on large synthetic html" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "<html><body><main>");
    var k: usize = 0;
    while (k < 4000) : (k += 1) {
        try buf.appendSlice(alloc, "<span class=\"a\">word <b>x</b> <i>y</i></span> ");
    }
    try buf.appendSlice(alloc, "</main></body></html>");
    const text = htmlToText(buf.items);
    defer alloc.free(text);
    try std.testing.expect(text.len > 1000);
}

test "formatWikimediaPagesAlloc parses pages and decodes unicode" {
    const body =
        \\{"pages":[{"id":11398,"key":"Risto_Ryti","title":"Risto Ryti","description":"Suomen presidentti (1889\u20131956)","excerpt":"<span class=\"searchmatch\">Risto</span> Heikki Ryti oli p\u00e4\u00e4ministeri."}]}
    ;
    const res = formatWikimediaPagesAlloc(body, "fi");
    defer alloc.free(res.text);
    try std.testing.expectEqual(@as(usize, 1), res.count);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "1. Risto Ryti") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "https://fi.wikipedia.org/wiki/Risto_Ryti") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "1889–1956") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "pääministeri.") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "searchmatch") == null);
}

test "formatGenericJsonResultsAlloc parses searxng results" {
    const body =
        \\{"results":[{"title":"Example","url":"https://example.com","content":"Hello <b>world</b>"}]}
    ;
    const res = formatGenericJsonResultsAlloc(body);
    defer alloc.free(res.text);
    try std.testing.expectEqual(@as(usize, 1), res.count);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "1. Example") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "https://example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "Hello world") != null);
}
