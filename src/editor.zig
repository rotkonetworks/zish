// editor.zig - clean line editor architecture
// design: single source of truth, batched output, zero alloc hot path

const std = @import("std");
const compat = @import("compat.zig");
const keywords = @import("keywords.zig");
const render_pipeline = @import("render_pipeline.zig");
const unicode = @import("unicode.zig");

// ANSI color codes
pub const Color = struct {
    pub const reset: []const u8 = "\x1b[0m";
    pub const bold: []const u8 = "\x1b[1m";
    pub const dim: []const u8 = "\x1b[2m";
    pub const green: []const u8 = "\x1b[32m"; // strings
    pub const cyan: []const u8 = "\x1b[36m"; // variables
    pub const magenta: []const u8 = "\x1b[35m"; // keywords
    pub const blue: []const u8 = "\x1b[34m"; // builtins
    pub const gray: []const u8 = "\x1b[90m"; // comments
    pub const yellow: []const u8 = "\x1b[33m"; // escapes
    pub const flag: []const u8 = "\x1b[94m"; // flags (committed, distinct from ghost gray)
};

pub const LINE_BUF_SIZE = 4096;
pub const RENDER_BUF_SIZE = 65536; // 64KB for large multiline content

pub const ViMode = enum { insert, normal };

/// bounded number of undo levels kept (each snapshot is a full LINE_BUF_SIZE
/// copy; Shell is heap-allocated via allocator.create so this is fine memory-
/// wise, but keep it small — it's a line editor, not a full text editor).
pub const UNDO_HISTORY = 16;

const Snapshot = struct {
    text: [LINE_BUF_SIZE]u8 = undefined,
    len: u16 = 0,
    cursor: u16 = 0,
};

pub const utf8CharLen = unicode.utf8CharLen;
pub const utf8PrevChar = unicode.utf8PrevChar;
pub const utf8NextChar = unicode.utf8NextChar;
pub const utf8FloorBoundary = unicode.utf8FloorBoundary;
pub const utf8CodepointCount = unicode.utf8CodepointCount;

/// pure text buffer - no rendering logic
pub const EditBuffer = struct {
    text: [LINE_BUF_SIZE]u8 = undefined,
    len: u16 = 0,
    cursor: u16 = 0,
    vi_mode: ViMode = .insert,

    // Undo/redo: bounded ring of full-buffer snapshots. `saveUndo()` pushes
    // the pre-edit state onto the undo stack and clears the redo stack (a
    // new edit invalidates any redo history — matches vim). `undo()` pops
    // the undo stack, pushing the *current* state onto the redo stack first
    // so `Ctrl-R` can restore it. `redo()` is the mirror image.
    undo_stack: [UNDO_HISTORY]Snapshot = undefined,
    undo_top: u8 = 0, // number of valid entries in undo_stack
    redo_stack: [UNDO_HISTORY]Snapshot = undefined,
    redo_top: u8 = 0,

    const Self = @This();

    fn snapshotCurrent(self: *const Self) Snapshot {
        var s = Snapshot{ .len = self.len, .cursor = self.cursor };
        @memcpy(s.text[0..self.len], self.text[0..self.len]);
        return s;
    }

    fn applySnapshot(self: *Self, s: *const Snapshot) void {
        @memcpy(self.text[0..s.len], s.text[0..s.len]);
        self.len = s.len;
        self.cursor = s.cursor;
    }

    /// Save current state for undo. Call before destructive edits.
    /// Clears the redo stack — a fresh edit invalidates old redo history.
    pub fn saveUndo(self: *Self) void {
        if (self.undo_top >= UNDO_HISTORY) {
            // drop the oldest entry to make room (shift down)
            for (0..UNDO_HISTORY - 1) |i| self.undo_stack[i] = self.undo_stack[i + 1];
            self.undo_top = UNDO_HISTORY - 1;
        }
        self.undo_stack[self.undo_top] = self.snapshotCurrent();
        self.undo_top += 1;
        self.redo_top = 0;
    }

    /// Restore the most recent undo snapshot, pushing the current state to redo.
    pub fn undo(self: *Self) bool {
        if (self.undo_top == 0) return false;
        if (self.redo_top < UNDO_HISTORY) {
            self.redo_stack[self.redo_top] = self.snapshotCurrent();
            self.redo_top += 1;
        }
        self.undo_top -= 1;
        self.applySnapshot(&self.undo_stack[self.undo_top]);
        return true;
    }

    /// Re-apply the most recently undone change.
    pub fn redo(self: *Self) bool {
        if (self.redo_top == 0) return false;
        if (self.undo_top < UNDO_HISTORY) {
            self.undo_stack[self.undo_top] = self.snapshotCurrent();
            self.undo_top += 1;
        }
        self.redo_top -= 1;
        self.applySnapshot(&self.redo_stack[self.redo_top]);
        return true;
    }

    pub fn insert(self: *Self, char: u8) bool {
        if (self.len >= LINE_BUF_SIZE - 1) return false;
        // shift right from cursor
        if (self.cursor < self.len) {
            std.mem.copyBackwards(
                u8,
                self.text[self.cursor + 1 .. self.len + 1],
                self.text[self.cursor .. self.len],
            );
        }
        self.text[self.cursor] = char;
        self.len += 1;
        self.cursor += 1;
        return true;
    }

    pub fn insertSlice(self: *Self, chars: []const u8) usize {
        const avail: usize = (LINE_BUF_SIZE - 1) -| self.len;
        if (avail == 0 or chars.len == 0) return 0;
        const take = if (chars.len > avail) utf8FloorBoundary(chars, avail) else chars.len;
        if (take == 0) return 0;
        if (self.cursor < self.len) {
            std.mem.copyBackwards(
                u8,
                self.text[self.cursor + take .. self.len + take],
                self.text[self.cursor .. self.len],
            );
        }
        @memcpy(self.text[self.cursor .. self.cursor + take], chars[0..take]);
        self.len += @intCast(take);
        self.cursor += @intCast(take);
        return take;
    }

    pub fn deleteByteRange(self: *Self, start: u16, end: u16) bool {
        const s = @min(start, self.len);
        const e = @min(end, self.len);
        if (s >= e) return false;
        const removed = e - s;
        if (e < self.len) {
            std.mem.copyForwards(
                u8,
                self.text[s .. self.len - removed],
                self.text[e..self.len],
            );
        }
        self.len -= removed;
        self.cursor = s;
        return true;
    }

    pub fn delete(self: *Self) bool {
        if (self.cursor == 0) return false;
        const char_start: u16 = @intCast(utf8PrevChar(self.slice(), self.cursor));
        return self.deleteByteRange(char_start, self.cursor);
    }

    pub fn deleteForward(self: *Self) bool {
        if (self.cursor >= self.len) return false;
        const del_end: u16 = @intCast(utf8NextChar(self.slice(), self.cursor));
        return self.deleteByteRange(self.cursor, del_end);
    }

    pub fn transposeChars(self: *Self) bool {
        const s = self.slice();
        var c1_start: usize = 0;
        var mid: usize = 0;
        var c2_end: usize = 0;
        var next_cursor: usize = 0;

        if (self.cursor > 0 and self.cursor < self.len) {
            c1_start = utf8PrevChar(s, self.cursor);
            mid = self.cursor;
            c2_end = utf8NextChar(s, self.cursor);
            next_cursor = c2_end;
        } else if (self.cursor == self.len and self.cursor > 0) {
            mid = utf8PrevChar(s, self.cursor);
            if (mid == 0) return false;
            c1_start = utf8PrevChar(s, mid);
            c2_end = self.cursor;
            next_cursor = self.len;
        } else {
            return false;
        }

        const len1 = mid - c1_start;
        const len2 = c2_end - mid;
        if (len1 == 0 or len2 == 0 or len1 > 4) return false;
        var tmp: [4]u8 = undefined;
        @memcpy(tmp[0..len1], self.text[c1_start..mid]);
        std.mem.copyForwards(u8, self.text[c1_start .. c1_start + len2], self.text[mid..c2_end]);
        @memcpy(self.text[c1_start + len2 .. c2_end], tmp[0..len1]);
        self.cursor = @intCast(next_cursor);
        return true;
    }

    pub fn clear(self: *Self) void {
        self.len = 0;
        self.cursor = 0;
    }

    pub fn set(self: *Self, content: []const u8) void {
        const n: u16 = @intCast(if (content.len > LINE_BUF_SIZE - 1)
            utf8FloorBoundary(content, LINE_BUF_SIZE - 1)
        else
            content.len);
        @memcpy(self.text[0..n], content[0..n]);
        self.len = n;
        self.cursor = n;
    }

    pub fn slice(self: *const Self) []const u8 {
        return self.text[0..self.len];
    }

    pub fn moveLeft(self: *Self) bool {
        if (self.cursor == 0) return false;
        self.cursor = @intCast(utf8PrevChar(self.slice(), self.cursor));
        return true;
    }

    pub fn moveRight(self: *Self) bool {
        if (self.cursor >= self.len) return false;
        self.cursor = @intCast(utf8NextChar(self.slice(), self.cursor));
        return true;
    }

    pub fn moveEnd(self: *Self) void {
        // G: end of the whole buffer, not just the current line.
        self.cursor = self.len;
    }

    /// move to start of current line (after newline or pos 0)
    pub fn moveLineStart(self: *Self) void {
        while (self.cursor > 0 and self.text[self.cursor - 1] != '\n') {
            self.cursor -= 1;
        }
    }

    /// move to end of current line (before newline or end)
    pub fn moveLineEnd(self: *Self) void {
        while (self.cursor < self.len and self.text[self.cursor] != '\n') {
            self.cursor += 1;
        }
    }

    /// count newlines in buffer
    pub fn lineCount(self: *const Self) u16 {
        var count: u16 = 1;
        for (self.text[0..self.len]) |c| {
            if (c == '\n') count += 1;
        }
        return count;
    }

    /// column offset within current line (chars since last \n or start)
    pub fn currentCol(self: *const Self) u16 {
        var col: u16 = 0;
        var i = self.cursor;
        while (i > 0 and self.text[i - 1] != '\n') {
            i -= 1;
            col += 1;
        }
        return col;
    }

    /// move cursor up one line, preserving column where possible
    pub fn moveUp(self: *Self) bool {
        const col = self.currentCol();
        // find start of current line
        const line_start = self.cursor - col;
        if (line_start == 0) return false; // already on first line
        // go to end of previous line (before the \n)
        const prev_end = line_start - 1;
        // find start of previous line
        var prev_start = prev_end;
        while (prev_start > 0 and self.text[prev_start - 1] != '\n') {
            prev_start -= 1;
        }
        const prev_len = prev_end - prev_start;
        var target: u16 = @intCast(prev_start + @min(col, prev_len));
        // Snap to UTF-8 character boundary (don't land on continuation byte)
        const snapped: u16 = @intCast(utf8FloorBoundary(self.slice(), target));
        target = if (snapped >= prev_start) snapped else @intCast(prev_start);
        self.cursor = target;
        return true;
    }

    /// move cursor down one line, preserving column where possible
    pub fn moveDown(self: *Self) bool {
        const col = self.currentCol();
        // find end of current line
        var pos: u16 = self.cursor;
        while (pos < self.len and self.text[pos] != '\n') {
            pos += 1;
        }
        if (pos >= self.len) return false; // already on last line
        // skip the \n to get to next line start
        const next_start = pos + 1;
        // find end of next line
        var next_end = next_start;
        while (next_end < self.len and self.text[next_end] != '\n') {
            next_end += 1;
        }
        const next_len = next_end - next_start;
        var target: u16 = @intCast(next_start + @min(col, next_len));
        // Snap to UTF-8 character boundary (don't land on continuation byte)
        const snapped: u16 = @intCast(utf8FloorBoundary(self.slice(), target));
        target = if (snapped >= next_start) snapped else @intCast(next_start);
        self.cursor = target;
        return true;
    }

    // ── Vi-mode motions ──

    fn isWordChar(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c >= 0x80;
    }

    /// put cursor at first non-blank of line (vi '^')
    pub fn moveFirstNonBlank(self: *Self) void {
        self.moveLineStart();
        while (self.cursor < self.len and (self.text[self.cursor] == ' ' or self.text[self.cursor] == '\t'))
            self.cursor += 1;
    }
};

/// Single owner for terminal row/col/deferred-wrap tracking across cursor
/// calculation, content emission, and ghost-text emission.
pub const PosTracker = struct {
    row: u16 = 0,
    col: u16 = 0,
    via_newline: bool = false,

    pub fn newline(self: *PosTracker, cont_marker_len: u16) void {
        if (!(self.col == 0 and self.row > 0 and !self.via_newline)) {
            self.row += 1;
        }
        self.col = cont_marker_len;
        self.via_newline = true;
    }

    pub fn tab(self: *PosTracker, w: u16) void {
        if (self.col == 0 and self.row > 0 and !self.via_newline) {
            self.row -= 1;
            if (w > 0) self.col = w - 1;
            return;
        }
        const next_col: u32 = ((@as(u32, self.col) / 8) + 1) * 8;
        if (w > 0 and next_col >= w) {
            self.col = w - 1;
        } else {
            self.col = @intCast(@min(next_col, std.math.maxInt(u16)));
        }
        self.via_newline = false;
    }

    pub fn advancePrompt(self: *PosTracker, s: []const u8, w: u16) void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == 0x1b) {
                i = unicode.skipEscape(s, i);
                continue;
            }
            if (c == '\n') {
                self.newline(0);
                i += 1;
                continue;
            }
            if (c == '\r') {
                if (self.col == 0 and self.row > 0 and !self.via_newline) {
                    self.row -= 1;
                }
                self.col = 0;
                self.via_newline = true;
                i += 1;
                continue;
            }
            if (c == '\t') {
                self.tab(w);
                i += 1;
                continue;
            }
            const cl = unicode.nextCluster(s, i);
            self.advance(cl.width, w);
            i += cl.byte_len;
        }
    }

    pub fn advance(self: *PosTracker, cw: u2, w: u16) void {
        if (cw == 0) return;
        if (w == 0) {
            self.col +|= cw;
            self.via_newline = false;
            return;
        }
        const col_w: u32 = @as(u32, self.col) + cw;
        if (cw > 1 and col_w > w and self.col > 0) {
            // Wide glyph cannot fit in the 1 remaining cell: terminal leaves
            // the last cell blank, wraps, and draws the glyph at col 0..cw.
            self.row +|= 1;
            self.col = cw;
            self.via_newline = false;
            if (self.col >= w) {
                self.row +|= 1;
                self.col = 0;
            }
            return;
        }
        self.via_newline = false;
        if (col_w >= w) {
            self.row +|= 1;
            self.col = 0;
        } else {
            self.col = @intCast(col_w);
        }
    }
};

/// terminal output state
pub const TermState = struct {
    row: u16 = 0, // cursor row relative to prompt
    col: u16 = 0, // cursor column
    rows_owned: u16 = 1, // rows our content spans
    width: u16 = 0, // must be set via resize()
    height: u16 = 0, // must be set via resize()
};

/// zero-allocation syntax highlighter - state machine
pub const SyntaxHighlighter = struct {
    state: State = .normal,
    word_buf: [128]u8 = undefined,
    word_len: u8 = 0,
    at_line_start: bool = true,
    first_word: bool = true,
    dq_after_dollar: bool = false,

    const State = enum {
        normal,
        word,
        string_sq, // single quote
        string_dq, // double quote
        variable,
        comment,
        escape,
    };

    const Self = @This();

    pub fn feedChar(self: *Self, out: *TermView, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (bytes.len == 1) {
            self.feed(out, bytes[0]);
            return;
        }
        // Emit multibyte UTF-8 sequences atomically so no ANSI code can ever
        // land between lead and continuation bytes.
        switch (self.state) {
            .normal => {
                _ = out.emit(bytes);
                self.at_line_start = false;
            },
            .word => {
                self.flushWord(out);
                self.state = .normal;
                _ = out.emit(bytes);
                self.at_line_start = false;
            },
            .string_sq, .comment => {
                _ = out.emit(bytes);
            },
            .string_dq => {
                if (self.dq_after_dollar) {
                    _ = out.emit(Color.green);
                    self.dq_after_dollar = false;
                }
                _ = out.emit(bytes);
            },
            .variable => {
                _ = out.emit(Color.reset);
                self.state = .normal;
                _ = out.emit(bytes);
                self.at_line_start = false;
            },
            .escape => {
                _ = out.emit(bytes);
                _ = out.emit(Color.reset);
                self.state = .normal;
            },
        }
    }

    pub fn feed(self: *Self, out: *TermView, c: u8) void {
        switch (self.state) {
            .normal => self.handleNormal(out, c),
            .word => self.handleWord(out, c),
            .string_sq => self.handleStringSq(out, c),
            .string_dq => self.handleStringDq(out, c),
            .variable => self.handleVariable(out, c),
            .comment => self.handleComment(out, c),
            .escape => self.handleEscape(out, c),
        }
    }

    fn handleNormal(self: *Self, out: *TermView, c: u8) void {
        switch (c) {
            'a'...'z', 'A'...'Z', '_', '-', '.', '/', '0'...'9' => {
                self.state = .word;
                self.word_buf[0] = c;
                self.word_len = 1;
            },
            '\'' => {
                self.state = .string_sq;
                _ = out.emit(Color.green);
                _ = out.emitByte(c);
            },
            '"' => {
                self.state = .string_dq;
                self.dq_after_dollar = false;
                _ = out.emit(Color.green);
                _ = out.emitByte(c);
            },
            '$' => {
                self.state = .variable;
                _ = out.emit(Color.cyan);
                _ = out.emitByte(c);
            },
            '#' => {
                if (self.at_line_start or self.first_word) {
                    self.state = .comment;
                    _ = out.emit(Color.gray);
                }
                _ = out.emitByte(c);
            },
            '\\' => {
                self.state = .escape;
                _ = out.emit(Color.yellow);
                _ = out.emitByte(c);
            },
            ' ', '\t' => {
                _ = out.emitByte(c);
                // space after first word means next words aren't commands
                if (!self.at_line_start) self.first_word = false;
            },
            ';', '|', '&' => {
                _ = out.emit(Color.magenta);
                _ = out.emitByte(c);
                _ = out.emit(Color.reset);
                self.first_word = true; // next word is a command
            },
            '>', '<' => {
                _ = out.emit(Color.magenta);
                _ = out.emitByte(c);
                _ = out.emit(Color.reset);
            },
            else => {
                _ = out.emitByte(c);
                self.at_line_start = false;
            },
        }
        if (c != ' ' and c != '\t') self.at_line_start = false;
    }

    fn handleWord(self: *Self, out: *TermView, c: u8) void {
        switch (c) {
            'a'...'z', 'A'...'Z', '_', '-', '.', '/', '0'...'9' => {
                if (self.word_len >= 127) {
                    // Buffer full — flush current word and start fresh.
                    // Without this, chars are silently dropped, causing
                    // render_col to desync from actual terminal position.
                    self.flushWord(out);
                }
                self.word_buf[self.word_len] = c;
                self.word_len += 1;
            },
            else => {
                self.flushWord(out);
                self.state = .normal;
                self.handleNormal(out, c);
            },
        }
    }

    fn handleStringSq(self: *Self, out: *TermView, c: u8) void {
        _ = out.emitByte(c);
        if (c == '\'') {
            _ = out.emit(Color.reset);
            self.state = .normal;
        }
    }

    fn handleStringDq(self: *Self, out: *TermView, c: u8) void {
        if (c == '$') {
            _ = out.emit(Color.cyan);
            _ = out.emitByte(c);
            self.dq_after_dollar = true;
        } else {
            if (c != '"' and self.dq_after_dollar) {
                _ = out.emit(Color.green);
                self.dq_after_dollar = false;
            }
            _ = out.emitByte(c);
            if (c == '"') {
                _ = out.emit(Color.reset);
                self.state = .normal;
                self.dq_after_dollar = false;
            }
        }
    }

    fn handleVariable(self: *Self, out: *TermView, c: u8) void {
        switch (c) {
            'a'...'z', 'A'...'Z', '_', '0'...'9', '{', '}', '?', '#', '@', '*' => {
                _ = out.emitByte(c);
            },
            else => {
                _ = out.emit(Color.reset);
                self.state = .normal;
                self.handleNormal(out, c);
            },
        }
    }

    fn handleComment(_: *Self, out: *TermView, c: u8) void {
        // comments go to end of line - newlines handled by caller
        _ = out.emitByte(c);
    }

    fn handleEscape(self: *Self, out: *TermView, c: u8) void {
        _ = out.emitByte(c);
        _ = out.emit(Color.reset);
        self.state = .normal;
    }

    pub fn flushWord(self: *Self, out: *TermView) void {
        if (self.word_len == 0) return;
        const word = self.word_buf[0..self.word_len];

        // determine color based on word type
        if (self.first_word) {
            if (keywords.isKeyword(word)) {
                _ = out.emit(Color.magenta);
            } else if (keywords.isBuiltin(word)) {
                _ = out.emit(Color.blue);
            }
        } else if (word.len > 1 and word[0] == '-') {
            // flags: --verbose, -f (committed, NOT ghost-gray)
            _ = out.emit(Color.flag);
        } else if (word.len > 0 and word[0] >= '0' and word[0] <= '9') {
            // numbers
            _ = out.emit(Color.yellow);
        }

        _ = out.emit(word);
        _ = out.emit(Color.reset);
        self.word_len = 0;
        self.first_word = false;
    }
};

/// batched terminal output - single write() per render
pub const TermView = struct {
    out: [RENDER_BUF_SIZE]u8 = undefined,
    out_len: usize = 0,
    term: TermState = .{},
    last_hash: u64 = 0,
    last_cursor: u16 = 0,
    last_width: u16 = 0,
    fd: compat.posix.fd_t,
    // ghost text suggestion (set by Shell, rendered after content in dim)
    ghost_text: []const u8 = "",

    const Self = @This();

    pub fn init(fd: compat.posix.fd_t) Self {
        var self = Self{ .fd = fd };
        self.updateSize();
        self.last_width = self.term.width;
        return self;
    }

    /// query terminal size via ioctl
    pub fn updateSize(self: *Self) void {
        var ws: compat.posix.winsize = undefined;
        if (std.posix.system.ioctl(self.fd, compat.posix.T.IOCGWINSZ, @intFromPtr(&ws)) == 0) {
            if (ws.col > 0) self.term.width = ws.col;
            if (ws.row > 0) self.term.height = ws.row;
        }
        // fallback if ioctl fails
        if (self.term.width == 0) self.term.width = 80;
        if (self.term.height == 0) self.term.height = 24;
    }

    /// check if buffer has space (with margin for escape sequences)
    pub fn hasSpace(self: *const Self, needed: usize) bool {
        return self.out_len + needed + 64 < RENDER_BUF_SIZE;
    }

    /// queue bytes (no syscall) - returns false if buffer full
    pub fn emit(self: *Self, bytes: []const u8) bool {
        if (!self.hasSpace(bytes.len)) return false;
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        self.out_len += bytes.len;
        return true;
    }

    pub fn emitByte(self: *Self, b: u8) bool {
        if (!self.hasSpace(1)) return false;
        self.out[self.out_len] = b;
        self.out_len += 1;
        return true;
    }

    /// emit CSI escape sequence
    pub fn emitCSI(self: *Self, comptime fmt: []const u8, args: anytype) bool {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "\x1b[" ++ fmt, args) catch return false;
        return self.emit(s);
    }

    /// flush to terminal
    pub fn flush(self: *Self) !void {
        if (self.out_len == 0) return;
        _ = try compat.posix.write(self.fd, self.out[0..self.out_len]);
        self.out_len = 0;
    }

    /// move to row/col relative to our region
    pub fn moveTo(self: *Self, row: u16, col: u16) void {
        const dr = @as(i16, @intCast(row)) - @as(i16, @intCast(self.term.row));
        if (dr != 0 or col != self.term.col) {
            // absolute column is more reliable
            if (dr < 0) _ = self.emitCSI("{d}A", .{@as(u16, @intCast(-dr))});
            if (dr > 0) _ = self.emitCSI("{d}B", .{@as(u16, @intCast(dr))});
            _ = self.emit("\r");
            if (col > 0) _ = self.emitCSI("{d}C", .{col});
        }
        self.term.row = row;
        self.term.col = col;
    }

    /// clear line from cursor
    pub fn clearToEOL(self: *Self) void {
        _ = self.emit("\x1b[K");
    }

    /// Render the edit buffer to the terminal.
    ///
    /// The deferred-wrap cursor correction lives in render_pipeline.positionCursor
    /// (a standalone function with regression tests) so it cannot be accidentally
    /// deleted by changes to content emission or syntax highlighting.
    pub fn render(
        self: *Self,
        buf: *const EditBuffer,
        prompt: []const u8,
        prompt_visible_len: u16,
    ) !void {
        // dynamic size check
        self.updateSize();

        const text = buf.slice();
        var hash = std.hash.Wyhash.hash(0, text);
        if (self.ghost_text.len > 0) hash ^= std.hash.Wyhash.hash(1, self.ghost_text);

        // detect size change - force redraw when width changes
        const size_changed = self.term.width != self.last_width;
        if (size_changed) {
            self.last_width = self.term.width;
        }

        // skip if nothing changed
        if (!size_changed and hash == self.last_hash and buf.cursor == self.last_cursor) {
            return;
        }

        const w = self.term.width;
        // No gutter glyph on continuation lines: a decoration is not
        // selectable-excludable and would land in copied text.
        const cont_marker_len: u16 = 0;

        // When a single-line prompt is wider than the terminal it is truncated
        // on emit to (w-4) visible cols + ".. " (or a shortened ".. " suffix
        // when w <= 3). Multi-line prompts are not truncated; their exact
        // ending (row, col, via_newline) is tracked across all lines.
        const is_multiline_prompt = std.mem.indexOfAny(u8, prompt, "\n\r") != null;
        const truncated_prompt = !is_multiline_prompt and w > 0 and prompt_visible_len >= w;
        const prompt_trunc = if (truncated_prompt and w >= 4)
            unicode.truncateAnsiPrefix(prompt, w - 4)
        else
            unicode.WidthPrefix{ .byte_len = prompt.len, .cols = prompt_visible_len };
        var prompt_pos = PosTracker{};
        if (truncated_prompt) {
            prompt_pos.col = if (w <= 3) w -| 1 else @intCast(prompt_trunc.cols + 3);
        } else if (is_multiline_prompt or std.mem.indexOfScalar(u8, prompt, '\t') != null) {
            prompt_pos.advancePrompt(prompt, w);
        } else {
            prompt_pos.col = prompt_visible_len;
        }

        // compute cursor position in content
        var cursor_pos = prompt_pos;
        const cursor_slice = text[0..buf.cursor];
        var ci: usize = 0;
        while (ci < cursor_slice.len) {
            if (cursor_slice[ci] == '\n') {
                cursor_pos.newline(cont_marker_len);
                ci += 1;
            } else if (cursor_slice[ci] == '\t') {
                const spaces: u16 = 8 - (cursor_pos.col % 8);
                var sp: u16 = 0;
                while (sp < spaces) : (sp += 1) cursor_pos.advance(1, w);
                ci += 1;
            } else {
                const cl = unicode.nextCluster(cursor_slice, ci);
                cursor_pos.advance(cl.width, w);
                ci += cl.byte_len;
            }
        }

        // move to start of our region. Clamp the cursor-up to (height-1): if our
        // content is taller than the screen the prompt-start scrolled off the
        // top, so moving up by more than that saturates at the top margin and the
        // following \x1b[J would erase the whole viewport (the small-window
        // blank-flash). positionCursor already clamps term.row; this is a
        // defensive backstop in case it was set elsewhere.
        if (self.term.row > 0) {
            const max_up: u16 = if (self.term.height > 0) self.term.height - 1 else self.term.row;
            const up = @min(self.term.row, max_up);
            if (up > 0) _ = self.emitCSI("{d}A", .{up});
        }
        _ = self.emit("\r");

        // clear from start of our region to end of screen
        _ = self.emit("\x1b[J");

        // emit prompt — truncate if single-line and wider than terminal
        if (truncated_prompt) {
            if (w <= 3) {
                _ = self.emit("\x1b[0m");
                _ = self.emit(".. "[0 .. w -| 1]);
            } else {
                _ = self.emit(prompt[0..prompt_trunc.byte_len]);
                _ = self.emit("\x1b[0m.. ");
            }
        } else {
            _ = self.emit(prompt);
        }

        // track rendering position as we emit (seeded identically to cursor_pos)
        var render_pos = prompt_pos;

        // emit content with syntax highlighting and continuation markers
        var hl = SyntaxHighlighter{};
        var ti: usize = 0;
        while (ti < text.len) {
            // flush buffer if getting full (leave room for escape sequences)
            if (self.out_len > RENDER_BUF_SIZE - 256) {
                try self.flush();
            }
            if (text[ti] == '\n') {
                hl.flushWord(self);
                _ = self.emit(Color.reset);
                self.clearToEOL();
                _ = self.emitByte('\n');
                hl.at_line_start = true;
                hl.first_word = true;
                render_pos.newline(cont_marker_len);
                ti += 1;
            } else if (text[ti] == '\t') {
                hl.flushWord(self);
                const spaces: u16 = 8 - (render_pos.col % 8);
                var sp: u16 = 0;
                while (sp < spaces) : (sp += 1) {
                    if (self.out_len > RENDER_BUF_SIZE - 256) try self.flush();
                    _ = self.emitByte(' ');
                    render_pos.advance(1, w);
                }
                ti += 1;
            } else {
                const cl = unicode.nextCluster(text, ti);
                hl.feedChar(self, text[ti .. ti + cl.byte_len]);
                render_pos.advance(cl.width, w);
                ti += cl.byte_len;
            }
        }
        hl.flushWord(self);
        _ = self.emit(Color.reset);

        // render ghost text suggestion (two-tone: completes-current-token | future)
        if (self.ghost_text.len > 0 and buf.cursor == buf.len) {
            var ghost_match_len: usize = 0;
            while (ghost_match_len < self.ghost_text.len and
                self.ghost_text[ghost_match_len] != ' ' and
                self.ghost_text[ghost_match_len] != '\t' and
                self.ghost_text[ghost_match_len] != '\n')
            {
                ghost_match_len += 1;
            }

            // left: completes the token you're typing
            _ = self.emit(Color.cyan);
            self.emitGhostRun(self.ghost_text[0..ghost_match_len], &render_pos, w);
            // right: future (italic = placeholder, never reads as committed)
            _ = self.emit("\x1b[3;90m");
            self.emitGhostRun(self.ghost_text[ghost_match_len..], &render_pos, w);
            _ = self.emit(Color.reset);
        }

        // clear any leftover content after our text
        _ = self.emit("\x1b[J");

        // Cursor positioning with deferred-wrap correction.
        // Isolated in render_pipeline.zig with regression tests — do not inline.
        render_pipeline.positionCursor(
            self,
            render_pos.row,
            render_pos.col,
            cursor_pos.row,
            cursor_pos.col,
            buf.cursor == buf.len,
            w,
            hash,
            buf.cursor,
            render_pos.via_newline,
            cursor_pos.via_newline,
        );

        // Optional render trace for debugging the small-window blank bug.
        // Gated on $ZISH_RENDER_LOG (path). Zero cost when unset.
        debugLogRender(self, w, render_pos.row, render_pos.col, cursor_pos.row, cursor_pos.col, buf.len, buf.cursor);

        try self.flush();
    }

    fn emitGhostRun(self: *Self, s: []const u8, pos: *PosTracker, w: u16) void {
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '\n') break;
            if (s[i] == '\t') {
                const spaces: u16 = 8 - (pos.col % 8);
                if (self.out_len + spaces > RENDER_BUF_SIZE - 64) break;
                var sp: u16 = 0;
                while (sp < spaces) : (sp += 1) {
                    _ = self.emitByte(' ');
                    pos.advance(1, w);
                }
                i += 1;
                continue;
            }
            const cl = unicode.nextCluster(s, i);
            if (self.out_len + cl.byte_len > RENDER_BUF_SIZE - 64) break;
            _ = self.emit(s[i .. i + cl.byte_len]);
            pos.advance(cl.width, w);
            i += cl.byte_len;
        }
    }

    fn debugLogRender(self: *Self, w: u16, render_row: u16, render_col: u16, cursor_row: u16, cursor_col: u16, blen: u16, cur: u16) void {
        const path = compat.posix.getenv("ZISH_RENDER_LOG") orelse return;
        const f = std.Io.Dir.cwd().createFile(compat.io(), path, .{ .truncate = false }) catch return;
        defer f.close(compat.io());
        const end = f.length(compat.io()) catch 0;
        var buf: [2048]u8 = undefined;
        // header line: geometry + computed cursor model
        var w1: std.Io.Writer = .fixed(&buf);
        w1.print("RENDER w={d} h={d} | term.row={d} col={d} rows_owned={d} | render_row={d} col={d} cursor_row={d} col={d} | blen={d} cur={d} | bytes=", .{
            w, self.term.height, self.term.row, self.term.col, self.term.rows_owned,
            render_row, render_col, cursor_row, cursor_col, blen, cur,
        }) catch {};
        _ = f.writePositionalAll(compat.io(), w1.buffered(), end) catch return;
        // escaped emitted bytes
        var pos = end + w1.end;
        var eb: [16]u8 = undefined;
        for (self.out[0..self.out_len]) |c| {
            const s = switch (c) {
                0x1b => "<ESC>",
                '\r' => "<CR>",
                '\n' => "<LF>",
                else => blk: {
                    eb[0] = c;
                    break :blk eb[0..1];
                },
            };
            _ = f.writePositionalAll(compat.io(), s, pos) catch break;
            pos += s.len;
        }
        _ = f.writePositionalAll(compat.io(), "\n", pos) catch {};
    }

    /// call when done with line (enter, ctrl-c)
    pub fn finishLine(self: *Self) void {
        self.term.row = 0;
        self.term.col = 0;
        self.term.rows_owned = 1;
        // use sentinel that won't match any real hash to force next render
        self.last_hash = 0xDEADBEEF;
        self.last_cursor = 0xFFFF;
    }

};

// tests
test "EditBuffer insert and delete" {
    var buf = EditBuffer{};

    _ = buf.insert('a');
    _ = buf.insert('b');
    _ = buf.insert('c');
    try std.testing.expectEqualStrings("abc", buf.slice());
    try std.testing.expectEqual(@as(u16, 3), buf.cursor);

    _ = buf.delete();
    try std.testing.expectEqualStrings("ab", buf.slice());

    buf.cursor = 1;
    _ = buf.insert('x');
    try std.testing.expectEqualStrings("axb", buf.slice());
}

test "EditBuffer multiline" {
    var buf = EditBuffer{};
    buf.set("line1\nline2\nline3");
    try std.testing.expectEqual(@as(u16, 3), buf.lineCount());
}

test "EditBuffer undo" {
    var buf = EditBuffer{};
    buf.set("hello world");
    try std.testing.expectEqualStrings("hello world", buf.slice());

    // Save undo, then modify
    buf.saveUndo();
    buf.set("goodbye");
    try std.testing.expectEqualStrings("goodbye", buf.slice());

    // Undo restores
    try std.testing.expect(buf.undo());
    try std.testing.expectEqualStrings("hello world", buf.slice());

    // Second undo fails (single level)
    try std.testing.expect(!buf.undo());
}

test "EditBuffer undo preserves cursor" {
    var buf = EditBuffer{};
    _ = buf.insert('a');
    _ = buf.insert('b');
    _ = buf.insert('c');
    buf.cursor = 1; // cursor at 'b'

    buf.saveUndo();
    _ = buf.deleteForward(); // delete 'b'
    try std.testing.expectEqualStrings("ac", buf.slice());

    _ = buf.undo();
    try std.testing.expectEqualStrings("abc", buf.slice());
    try std.testing.expectEqual(@as(u16, 1), buf.cursor);
}

test "PosTracker handles ASCII, wide-char wrap, combining marks, and newlines" {
    var p = PosTracker{};
    p.advance(1, 10);
    try std.testing.expectEqual(@as(u16, 0), p.row);
    try std.testing.expectEqual(@as(u16, 1), p.col);

    // Exact fill with width-2 glyph enters deferred wrap.
    p = .{ .row = 0, .col = 8 };
    p.advance(2, 10);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 0), p.col);
    try std.testing.expect(!p.via_newline);

    // Zero-width combining mark preserves deferred-wrap state.
    p.advance(0, 10);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 0), p.col);
    try std.testing.expect(!p.via_newline);

    // Wide glyph with only 1 cell left wraps to next row occupying cols 0..2.
    p = .{ .row = 0, .col = 9 };
    p.advance(2, 10);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 2), p.col);
    try std.testing.expect(!p.via_newline);

    // Hard newline sets via_newline.
    p.newline(0);
    try std.testing.expectEqual(@as(u16, 2), p.row);
    try std.testing.expectEqual(@as(u16, 0), p.col);
    try std.testing.expect(p.via_newline);
}

test "SyntaxHighlighter.feedChar keeps multibyte UTF-8 atomic" {
    var view = TermView.init(compat.posix.STDERR_FILENO);
    var hl = SyntaxHighlighter{};
    const src = "\"กข\" \\ก";
    var i: usize = 0;
    while (i < src.len) {
        const clen = unicode.utf8CharLen(src, i);
        hl.feedChar(&view, src[i .. i + clen]);
        i += clen;
    }
    hl.flushWord(&view);
    const out = view.out[0..view.out_len];
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(std.mem.indexOf(u8, out, "กข") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ก") != null);
}

test "EditBuffer deleteByteRange, transposeChars, and UTF-8 set truncation" {
    var buf = EditBuffer{};
    buf.set("aกขb");
    try std.testing.expect(buf.deleteByteRange(1, 7));
    try std.testing.expectEqualStrings("ab", buf.slice());
    try std.testing.expectEqual(@as(u16, 1), buf.cursor);

    // Transpose at EOL with mixed widths.
    buf.set("aก");
    try std.testing.expect(buf.transposeChars());
    try std.testing.expectEqualStrings("กa", buf.slice());
    try std.testing.expectEqual(@as(u16, 4), buf.cursor);

    // Transpose in middle with 3-byte and 4-byte codepoints.
    buf.set("ก🦀z");
    buf.cursor = 3; // between ก and 🦀
    try std.testing.expect(buf.transposeChars());
    try std.testing.expectEqualStrings("🦀กz", buf.slice());
    try std.testing.expectEqual(@as(u16, 7), buf.cursor);

    // Truncation in set() never splits a trailing UTF-8 sequence.
    var big: [LINE_BUF_SIZE + 2]u8 = undefined;
    @memset(&big, 'x');
    @memcpy(big[LINE_BUF_SIZE - 2 .. LINE_BUF_SIZE + 1], "ก");
    buf.set(&big);
    try std.testing.expectEqual(@as(u16, LINE_BUF_SIZE - 2), buf.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf.slice()));

    // insertSlice near the buffer cap never splits a multibyte sequence.
    var fill: [LINE_BUF_SIZE - 2]u8 = undefined;
    @memset(&fill, 'x');
    buf.set(&fill);
    buf.cursor = buf.len;
    try std.testing.expectEqual(@as(usize, 0), buf.insertSlice("ก"));
    try std.testing.expectEqual(@as(u16, LINE_BUF_SIZE - 2), buf.len);
    try std.testing.expectEqual(@as(usize, 1), buf.insertSlice("xก"));
    try std.testing.expectEqual(@as(u16, LINE_BUF_SIZE - 1), buf.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf.slice()));
}

test "PosTracker.advancePrompt handles multi-line ANSI, wrapping, tabs, emoji, and u16 edge" {
    var p = PosTracker{};
    p.advancePrompt("line1\n> ", 80);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 2), p.col);
    try std.testing.expect(!p.via_newline);

    p = .{};
    p.advancePrompt("\n\x1b[1;37muser\x1b[0m 📦\n\x1b[1;32m❯\x1b[0m ", 80);
    try std.testing.expectEqual(@as(u16, 2), p.row);
    try std.testing.expectEqual(@as(u16, 2), p.col);

    p = .{};
    p.advancePrompt("\nabcdefghij\n> ", 6);
    try std.testing.expectEqual(@as(u16, 3), p.row);
    try std.testing.expectEqual(@as(u16, 2), p.col);

    // Exact-width line followed by \n consumes deferred wrap instead of double-incrementing.
    p = .{};
    p.advancePrompt("123456\n> ", 6);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 2), p.col);

    // Trailing \n leaves via_newline=true so positionCursor does not undo the row.
    p = .{};
    p.advancePrompt("line1\n", 80);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 0), p.col);
    try std.testing.expect(p.via_newline);

    // Tab stops and emoji clusters.
    p = .{};
    p.advancePrompt("ab\t> ", 80);
    try std.testing.expectEqual(@as(u16, 0), p.row);
    try std.testing.expectEqual(@as(u16, 10), p.col);

    p = .{};
    p.advancePrompt("🇹🇭 👍🏽> ", 80);
    try std.testing.expectEqual(@as(u16, 0), p.row);
    try std.testing.expectEqual(@as(u16, 7), p.col);

    // Wide char at u16 max width must not overflow.
    p = .{ .row = 0, .col = 65534 };
    p.advance(2, 65535);
    try std.testing.expectEqual(@as(u16, 1), p.row);
    try std.testing.expectEqual(@as(u16, 2), p.col);
}
