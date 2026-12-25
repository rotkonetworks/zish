// lexer.zig - flat state machine lexer for zish
// Design: one loop, one switch, explicit state transitions

const std = @import("std");
const types = @import("types.zig");

// Sentinel bytes for backslash-escaped characters that must survive expansion as
// literals. The expander converts these back to '$' / '`' in its output and never
// treats them as expansion triggers. Chosen from the control range so they cannot
// appear in normal shell input (validateShellSafe rejects raw control bytes).
pub const LIT_DOLLAR: u8 = 0x01;
pub const LIT_BACKTICK: u8 = 0x02;

// Sentinel bytes bracketing a double-quoted region inside a *mixed* word
// (`a"$x"b`, `$y"$x"`, `"*"$z`). Once the quotes are stripped, nothing else
// records which bytes were quoted, and field splitting and globbing must apply
// only outside them. The field builder (eval.zig, walkWord) honours them;
// every other expansion consumer drops them (expand.zig).
pub const QUOTE_BEGIN: u8 = 0x03;
pub const QUOTE_END: u8 = 0x04;

// Escape prefix for literal control bytes 0x01..0x05 decoded from `$'...'`
// inside a mixed word: `(LIT_CTRL, b + 0x40)` ('A'..'E'). Shifting by 0x40
// ensures the payload byte never itself equals any sentinel (so scans like
// `indexOfScalarPos(..., QUOTE_END)` can never stop prematurely).
pub const LIT_CTRL: u8 = 0x05;

pub const TokenType = enum {
    Word,
    String,              // quoted string content (for highlighting)
    DoubleQuotedString,  // double-quoted content

    // operators
    Pipe,           // |
    And,            // &&
    Or,             // ||
    Background,     // &
    Semicolon,      // ;
    DoubleSemi,     // ;;
    NewLine,        // \n

    // redirects
    RedirectInput,       // <
    RedirectOutput,      // >
    RedirectAppend,      // >>
    RedirectHereDoc,     // <<<
    RedirectHereDocLiteral, // <<
    RedirectStderr,      // 2>
    RedirectStderrAppend, // 2>>
    RedirectBoth,        // 2>&1
    RedirectToStderr,    // >&2
    RedirectAll,         // &>
    RedirectAllAppend,   // &>>
    RedirectFd,          // generic: n>, n>>, n<, n>&m, n<&m, n>&-, >|, >&word

    // process substitution
    ProcessSubstIn,      // <(
    ProcessSubstOut,     // >(

    // grouping
    LeftParen,      // (
    RightParen,     // )
    LeftBrace,      // {
    RightBrace,     // }
    TestOpen,       // [[
    TestClose,      // ]]
    ArithCommand,   // (( ... )) — value holds the inner expression text

    // keywords
    If, Then, Else, Elif, Fi,
    For, While, Until, Do, Done, In,
    Select,
    Case, Esac, Function,

    // special
    ParameterExpansion,
    CommandSubstitution,
    Eof,
};

pub const Token = struct {
    ty: TokenType,
    value: []const u8,
    line: u32,
    column: u32,

    pub const EMPTY = Token{ .ty = .Eof, .value = "", .line = 0, .column = 0 };
};

// All lexer states - explicit and visible
const State = enum {
    normal,
    word,
    // single quote
    sq,
    // double quote
    dq,
    dq_esc,
    dq_dollar,
    dq_dollar_brace,
    dq_dollar_paren,
    // unquoted dollar
    dollar,
    dollar_brace,
    dollar_paren,
    dollar_dparen,  // $((
    dollar_sq,      // $'...' ANSI-C quoting
    // backtick
    tick,
    tick_esc,
    // comment
    comment,
    // escape
    esc,
    // URL (e.g., https://example.com?a=1&b=2)
    url,
};

pub const Lexer = struct {
    input: []const u8,
    pos: usize,
    line: u32,
    column: u32,
    state: State,

    // token building
    token_start: usize,
    token_line: u32,
    token_col: u32,

    // double-buffering for token values (prevents overwrite when peeking).
    // Heap-allocated and sized from the input (see init), so a token can
    // never outgrow it: the old fixed 1 KiB buffers silently truncated any
    // longer quoted word and the command still ran with the cut-down text.
    buf: [2][]u8,
    allocator: std.mem.Allocator,
    overflow: bool = false,
    // Buffer offset where the current $'...' body starts.
    dsq_mark: usize = 0,
    // Quote state inside a $(...) body, so a quoted ( or ) is not counted.
    sub_quote: u8 = 0,
    sub_esc: bool = false,
    // Brace-expansion depth of the word around the current ${...}.
    outer_brace_depth: u32 = 0,
    buf_len: usize,
    buf_idx: u1,  // alternates between 0 and 1
    use_buf: bool,  // true if we're building into buffer

    // nesting counters
    paren_depth: u32,
    brace_depth: u32,

    const Self = @This();

    pub fn init(input: []const u8, allocator: std.mem.Allocator) !Self {
        try types.validateShellSafe(input);
        // A buffered token is built from input bytes; the lexer adds at most
        // two bytes per input byte (quote sentinels, `$x` -> `${x}`), so this
        // bound cannot be exceeded. bufAppend still fails closed if it were.
        const cap = input.len * 2 + 64;
        const b0 = try allocator.alloc(u8, cap);
        errdefer allocator.free(b0);
        const b1 = try allocator.alloc(u8, cap);
        return Self{
            .allocator = allocator,
            .input = input,
            .pos = 0,
            .line = 1,
            .column = 1,
            .state = .normal,
            .token_start = 0,
            .token_line = 1,
            .token_col = 1,
            .buf = .{ b0, b1 },
            .buf_len = 0,
            .buf_idx = 0,
            .use_buf = false,
            .paren_depth = 0,
            .brace_depth = 0,
        };
    }

    /// Track quoting inside a $(...) body. Returns true when `ch` is quoted
    /// (or is a quote/escape character), so the caller must not count it as
    /// a parenthesis: `$(echo "(")` was an UnterminatedExpansion.
    fn parenBodyQuoted(self: *Self, ch: u8) bool {
        if (self.sub_esc) {
            self.sub_esc = false;
            return true;
        }
        switch (self.sub_quote) {
            0 => switch (ch) {
                '\\' => {
                    self.sub_esc = true;
                    return true;
                },
                '\'', '"' => {
                    self.sub_quote = ch;
                    return true;
                },
                else => return false,
            },
            '\'' => {
                if (ch == '\'') self.sub_quote = 0;
                return true;
            },
            else => {
                if (ch == '\\') self.sub_esc = true else if (ch == '"') self.sub_quote = 0;
                return true;
            },
        }
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.buf[0]);
        self.allocator.free(self.buf[1]);
    }

    fn peek(self: *Self) ?u8 {
        return if (self.pos < self.input.len) self.input[self.pos] else null;
    }

    fn peekN(self: *Self, n: usize) ?u8 {
        const idx = self.pos + n;
        return if (idx < self.input.len) self.input[idx] else null;
    }

    fn advance(self: *Self) ?u8 {
        if (self.pos >= self.input.len) return null;
        const c = self.input[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.column = 1;
        } else {
            self.column += 1;
        }
        return c;
    }

    fn bufAppend(self: *Self, c: u8) void {
        if (self.buf_len < self.buf[self.buf_idx].len) {
            self.buf[self.buf_idx][self.buf_len] = c;
            self.buf_len += 1;
        } else {
            self.overflow = true; // reported by nextToken; never truncate silently
        }
    }

    fn bufAppendSlice(self: *Self, s: []const u8) void {
        for (s) |c| self.bufAppend(c);
    }

    fn startToken(self: *Self) void {
        self.token_start = self.pos;
        self.token_line = self.line;
        self.token_col = self.column;
        self.buf_len = 0;
        self.use_buf = false;
    }

    /// Hand the other buffer to the next token. Called when a token is actually
    /// EMITTED, never when one is merely started.
    ///
    /// A scan that emits nothing — a line continuation, a comment — wrote
    /// nothing, so consuming a rotation for it would hand the next token the
    /// buffer still holding the last emitted token's bytes. The parser holds one
    /// token of lookahead, so those bytes are still live, and the aliasing
    /// silently rewrote the word before a continuation:
    ///
    ///     echo 'xaa' \        ->  emitted  Aaa A      (bash: xaa A)
    ///       "A"
    ///
    /// Two consecutive emitted tokens always land in different buffers; that is
    /// the whole invariant, and it only needs to hold per emitted token.
    fn rotateBuf(self: *Self) void {
        self.buf_idx = 1 - self.buf_idx;
    }

    fn makeToken(self: *Self, ty: TokenType) Token {
        const value = if (self.use_buf)
            self.buf[self.buf_idx][0..self.buf_len]
        else
            self.input[self.token_start..self.pos];

        self.rotateBuf();
        return Token{
            .ty = if (ty == .Word) classifyWord(value) else ty,
            .value = value,
            .line = self.token_line,
            .column = self.token_col,
        };
    }

    /// A word that ended on a closing quote. Wholly quoted ('...' or "...")
    /// keeps its quoted token type with the sentinels removed; a mixed word
    /// (a"b", $x"y") becomes a Word that keeps them, so expansion can tell
    /// which bytes were quoted.
    fn finishQuoted(self: *Self, ty: TokenType) Token {
        std.debug.assert(self.use_buf);
        const b = self.buf[self.buf_idx][0..self.buf_len];
        const pure = b.len >= 2 and b[0] == QUOTE_BEGIN and b[b.len - 1] == QUOTE_END and
            std.mem.count(u8, b, &.{QUOTE_BEGIN}) == 1;
        if (!pure) return self.makeToken(.Word);
        // Drop the brackets in place.
        std.mem.copyForwards(u8, b[0 .. b.len - 2], b[1 .. b.len - 1]);
        self.buf_len -= 2;
        if (ty == .String) {
            // A single-quoted token is used verbatim, never expanded.
            for (self.buf[self.buf_idx][0..self.buf_len]) |*ch| {
                if (ch.* == LIT_DOLLAR) ch.* = '$' else if (ch.* == LIT_BACKTICK) ch.* = '`';
            }
        }
        return self.makeToken(ty);
    }

    // Build a static-lifetime "n<op>" string (e.g. "3>>", "1>&") for fd redirects.
    fn fdOpStr(fd: u8, op: []const u8) []const u8 {
        return switch (fd) {
            '0' => opFor("0", op),
            '1' => opFor("1", op),
            '2' => opFor("2", op),
            '3' => opFor("3", op),
            '4' => opFor("4", op),
            '5' => opFor("5", op),
            '6' => opFor("6", op),
            '7' => opFor("7", op),
            '8' => opFor("8", op),
            '9' => opFor("9", op),
            else => op,
        };
    }
    fn opFor(comptime d: []const u8, op: []const u8) []const u8 {
        if (std.mem.eql(u8, op, ">")) return d ++ ">";
        if (std.mem.eql(u8, op, ">>")) return d ++ ">>";
        if (std.mem.eql(u8, op, ">&")) return d ++ ">&";
        if (std.mem.eql(u8, op, "<")) return d ++ "<";
        if (std.mem.eql(u8, op, "<&")) return d ++ "<&";
        return op;
    }

    fn makeTokenValue(self: *Self, ty: TokenType, value: []const u8) Token {
        self.rotateBuf();
        return Token{
            .ty = ty,
            .value = value,
            .line = self.token_line,
            .column = self.token_col,
        };
    }

    // collect process substitution <(cmd) or >(cmd)
    fn collectProcessSubst(self: *Self, ty: TokenType) Token {
        _ = self.advance(); // skip opening (
        self.use_buf = true;
        var depth: u32 = 1;
        self.sub_quote = 0;
        self.sub_esc = false;

        while (depth > 0) {
            const ch = self.peek() orelse break;
            if (self.parenBodyQuoted(ch)) {
                // quoted: not a paren
            } else if (ch == '(') {
                depth += 1;
            } else if (ch == ')') {
                depth -= 1;
                if (depth == 0) {
                    _ = self.advance(); // skip closing )
                    break;
                }
            }
            self.bufAppend(ch);
            _ = self.advance();
        }

        // Take the value from the buffer it was built in, THEN rotate (as
        // makeToken does). Rotating first handed back the other buffer — the
        // previous token's bytes — so `cat <(echo 1) <(echo 2)` ran `echo 2`
        // for the first substitution.
        const value = self.buf[self.buf_idx][0..self.buf_len];
        self.rotateBuf();
        return Token{
            .ty = ty,
            .value = value,
            .line = self.token_line,
            .column = self.token_col,
        };
    }

    // Collect an array assignment literal `name=(...)` verbatim, from the opening
    // '(' through the matching ')'. Unlike the general word states, this copies the
    // raw bytes (quotes, $(...), `...`, ${...}, escapes) WITHOUT transforming them,
    // so the assignment evaluator can split elements on unquoted whitespace and apply
    // per-element quoting/expansion/word-splitting exactly like bash. Uses a private
    // depth counter so it never touches self.paren_depth (which the $()/quote
    // sub-states use for their own nesting).
    //
    // Precondition: current token buffer already holds `name=` and the current input
    // char is the opening '('.
    fn collectArrayLiteral(self: *Self) Token {
        self.switchToBuf();
        self.bufAppend('(');
        _ = self.advance(); // consume '('
        var depth: u32 = 1;
        while (true) {
            const ch = self.peek() orelse {
                // Unterminated array literal: emit what we have.
                self.state = .normal;
                return self.makeToken(.Word);
            };
            switch (ch) {
                '(' => {
                    depth += 1;
                    self.bufAppend(ch);
                    _ = self.advance();
                },
                ')' => {
                    depth -= 1;
                    self.bufAppend(ch);
                    _ = self.advance();
                    if (depth == 0) {
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }
                },
                '\'' => {
                    // single quotes: copy verbatim, no escapes, until closing '
                    self.bufAppend(ch);
                    _ = self.advance();
                    while (self.peek()) |q| {
                        self.bufAppend(q);
                        _ = self.advance();
                        if (q == '\'') break;
                    }
                },
                '"' => {
                    // double quotes: copy verbatim, honour backslash escapes so an
                    // escaped \" does not end the string early.
                    self.bufAppend(ch);
                    _ = self.advance();
                    while (self.peek()) |q| {
                        if (q == '\\') {
                            self.bufAppend(q);
                            _ = self.advance();
                            if (self.peek()) |e| {
                                self.bufAppend(e);
                                _ = self.advance();
                            }
                            continue;
                        }
                        self.bufAppend(q);
                        _ = self.advance();
                        if (q == '"') break;
                    }
                },
                '`' => {
                    // backtick command substitution: copy verbatim to closing `
                    self.bufAppend(ch);
                    _ = self.advance();
                    while (self.peek()) |q| {
                        if (q == '\\') {
                            self.bufAppend(q);
                            _ = self.advance();
                            if (self.peek()) |e| {
                                self.bufAppend(e);
                                _ = self.advance();
                            }
                            continue;
                        }
                        self.bufAppend(q);
                        _ = self.advance();
                        if (q == '`') break;
                    }
                },
                '\\' => {
                    self.bufAppend(ch);
                    _ = self.advance();
                    if (self.peek()) |e| {
                        self.bufAppend(e);
                        _ = self.advance();
                    }
                },
                else => {
                    self.bufAppend(ch);
                    _ = self.advance();
                },
            }
        }
    }

    pub fn nextToken(self: *Self) !Token {
        const tok = try self.scanToken();
        if (self.overflow) return error.TokenTooLong;
        return tok;
    }

    fn scanToken(self: *Self) !Token {
        while (true) {
            const c = self.peek();

            switch (self.state) {
                .normal => {
                    // skip whitespace (but not newlines)
                    if (c) |ch| {
                        if (ch == ' ' or ch == '\t') {
                            _ = self.advance();
                            continue;
                        }
                    }

                    if (c == null) {
                        return Token.EMPTY;
                    }

                    self.startToken();
                    const ch = c.?;

                    switch (ch) {
                        '#' => {
                            self.state = .comment;
                            _ = self.advance();
                        },
                        '\'' => {
                            _ = self.advance(); // skip opening quote
                            self.token_start = self.pos; // start AFTER quote
                            self.buf_len = 0;
                            self.use_buf = true;
                            self.bufAppend(QUOTE_BEGIN);
                            self.state = .sq;
                        },
                        '"' => {
                            _ = self.advance(); // skip opening quote
                            self.token_start = self.pos; // start AFTER quote
                            self.buf_len = 0;
                            self.use_buf = true;
                            self.bufAppend(QUOTE_BEGIN);
                            self.state = .dq;
                        },
                        '`' => {
                            self.state = .tick;
                            _ = self.advance();
                        },
                        '$' => {
                            self.state = .dollar;
                            _ = self.advance();
                        },
                        '\\' => {
                            self.state = .esc;
                            _ = self.advance();
                        },
                        '|' => {
                            _ = self.advance();
                            if (self.peek() == @as(u8, '|')) {
                                _ = self.advance();
                                return self.makeTokenValue(.Or, "||");
                            }
                            return self.makeTokenValue(.Pipe, "|");
                        },
                        '&' => {
                            _ = self.advance();
                            if (self.peek() == @as(u8, '&')) {
                                _ = self.advance();
                                return self.makeTokenValue(.And, "&&");
                            }
                            if (self.peek() == @as(u8, '>')) {
                                _ = self.advance(); // >
                                if (self.peek() == @as(u8, '>')) {
                                    _ = self.advance(); // second >
                                    return self.makeTokenValue(.RedirectAllAppend, "&>>");
                                }
                                return self.makeTokenValue(.RedirectAll, "&>");
                            }
                            return self.makeTokenValue(.Background, "&");
                        },
                        ';' => {
                            _ = self.advance();
                            if (self.peek() == @as(u8, ';')) {
                                _ = self.advance();
                                return self.makeTokenValue(.DoubleSemi, ";;");
                            }
                            return self.makeTokenValue(.Semicolon, ";");
                        },
                        '\n' => {
                            _ = self.advance();
                            return self.makeTokenValue(.NewLine, "\n");
                        },
                        '(' => {
                            // "((" (glued) opens an arithmetic command or the
                            // header of a C-style `for ((;;))`. Capture the inner
                            // text up to the matching "))" as one ArithCommand
                            // token; the parser decides how to use it. "( (" (with
                            // a space) stays two LeftParen — a nested subshell.
                            if (self.peekN(1) == @as(u8, '(')) {
                                _ = self.advance(); // first (
                                _ = self.advance(); // second (
                                self.use_buf = true;
                                self.buf_len = 0;
                                var depth: i32 = 0;
                                while (true) {
                                    const cc = self.peek() orelse return error.UnterminatedExpansion;
                                    if (cc == '(') {
                                        depth += 1;
                                        self.bufAppend('(');
                                        _ = self.advance();
                                    } else if (cc == ')') {
                                        if (depth == 0 and self.peekN(1) == @as(u8, ')')) {
                                            _ = self.advance(); // first )
                                            _ = self.advance(); // second )
                                            break;
                                        }
                                        depth -= 1;
                                        self.bufAppend(')');
                                        _ = self.advance();
                                    } else {
                                        self.bufAppend(cc);
                                        _ = self.advance();
                                    }
                                }
                                return self.makeToken(.ArithCommand);
                            }
                            _ = self.advance();
                            return self.makeTokenValue(.LeftParen, "(");
                        },
                        ')' => {
                            _ = self.advance();
                            return self.makeTokenValue(.RightParen, ")");
                        },
                        '{' => {
                            // Check if this is a brace expansion pattern {a,b} or {1..5}
                            // vs command grouping { cmd; } vs a plain word starting with '{'
                            if (self.isBraceExpansion()) {
                                self.brace_depth = 1;
                                self.state = .word;
                                _ = self.advance();
                            } else if (self.peekN(1)) |nxt| {
                                // Standalone '{' (followed by whitespace or a real shell
                                // operator) is the LeftBrace reserved word. '{' glued to
                                // word characters (`{}`, `{foo`, `{x,"y z"}`) starts a word;
                                // advance past '{' so `.word` does not treat an unmatched
                                // '{' as an unclosed brace expansion that swallows spaces.
                                if (!continuesWordAfterQuote(nxt)) {
                                    _ = self.advance();
                                    return self.makeTokenValue(.LeftBrace, "{");
                                }
                                _ = self.advance();
                                self.state = .word;
                            } else {
                                _ = self.advance();
                                return self.makeTokenValue(.LeftBrace, "{");
                            }
                        },
                        '}' => {
                            // Standalone '}' (followed by EOF, whitespace, or a real
                            // shell operator — not another word char or '}') is the
                            // RightBrace reserved word. Otherwise it starts a word
                            // (e.g. `}a`, `}}`).
                            if (self.peekN(1)) |nxt| {
                                if (continuesWordAfterQuote(nxt)) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            _ = self.advance();
                            return self.makeTokenValue(.RightBrace, "}");
                        },
                        '[' => {
                            // '[[' is the test-open keyword only when not immediately
                            // starting a longer word such as `[[:alpha:]]` or `[[foo]]`.
                            if (self.peekN(1) == @as(u8, '[')) {
                                const after = self.peekN(2);
                                if (after == null or !continuesWordAfterQuote(after.?)) {
                                    _ = self.advance();
                                    _ = self.advance();
                                    return self.makeTokenValue(.TestOpen, "[[");
                                }
                                self.state = .word;
                            } else if (self.peekN(1)) |nxt| {
                                // A lone '[' followed by whitespace/operator/EOF is the
                                // `test` builtin command word. Otherwise '[' begins a
                                // glob character class (e.g. [abc]*), or a `[[ ]]`
                                // pattern like [0-9]+ — lex the whole word so pathname
                                // expansion / the test evaluator sees the pattern.
                                if (isOperator(nxt)) {
                                    _ = self.advance();
                                    return self.makeTokenValue(.Word, "[");
                                }
                                self.state = .word;
                            } else {
                                _ = self.advance();
                                return self.makeTokenValue(.Word, "[");
                            }
                        },
                        ']' => {
                            if (self.peekN(1) == @as(u8, ']')) {
                                const after = self.peekN(2);
                                if (after == null or !continuesWordAfterQuote(after.?)) {
                                    _ = self.advance();
                                    _ = self.advance();
                                    return self.makeTokenValue(.TestClose, "]]");
                                }
                                self.state = .word;
                            } else if (self.peekN(1)) |nxt| {
                                if (continuesWordAfterQuote(nxt)) {
                                    self.state = .word;
                                } else {
                                    _ = self.advance();
                                    return self.makeTokenValue(.Word, "]");
                                }
                            } else {
                                _ = self.advance();
                                return self.makeTokenValue(.Word, "]");
                            }
                        },
                        '>' => {
                            _ = self.advance();
                            if (self.peek() == @as(u8, '(')) {
                                // >( process substitution - collect until matching )
                                return self.collectProcessSubst(.ProcessSubstOut);
                            }
                            if (self.peek() == @as(u8, '>')) {
                                _ = self.advance();
                                return self.makeTokenValue(.RedirectAppend, ">>");
                            }
                            if (self.peek() == @as(u8, '|')) {
                                // >| force truncate (noclobber override)
                                _ = self.advance();
                                return self.makeTokenValue(.RedirectFd, ">|");
                            }
                            if (self.peek() == @as(u8, '&')) {
                                if (self.peekN(1) == @as(u8, '2')) {
                                    _ = self.advance(); // &
                                    _ = self.advance(); // 2
                                    return self.makeTokenValue(.RedirectToStderr, ">&2");
                                }
                                // >&word or >&digit or >&- : consume '&', target parsed as word
                                _ = self.advance(); // &
                                return self.makeTokenValue(.RedirectFd, ">&");
                            }
                            return self.makeTokenValue(.RedirectOutput, ">");
                        },
                        '<' => {
                            _ = self.advance();
                            if (self.peek() == @as(u8, '(')) {
                                // <( process substitution - collect until matching )
                                return self.collectProcessSubst(.ProcessSubstIn);
                            }
                            if (self.peek() == @as(u8, '<')) {
                                _ = self.advance();
                                if (self.peek() == @as(u8, '<')) {
                                    _ = self.advance();
                                    return self.makeTokenValue(.RedirectHereDoc, "<<<");
                                }
                                return self.makeTokenValue(.RedirectHereDocLiteral, "<<");
                            }
                            if (self.peek() == @as(u8, '&')) {
                                // <&fd / <&word — dup a fd into stdin; <&- closes it
                                _ = self.advance();
                                return self.makeTokenValue(.RedirectFd, "<&");
                            }
                            return self.makeTokenValue(.RedirectInput, "<");
                        },
                        '0'...'9' => {
                            // fd redirect: n> n>> n>&m n>&- n< n<&m n<&-
                            if (self.peekN(1) == @as(u8, '>') or self.peekN(1) == @as(u8, '<')) {
                                const fd = ch;
                                const is_out = self.peekN(1) == @as(u8, '>');
                                _ = self.advance(); // digit
                                _ = self.advance(); // > or <

                                // keep existing token identities for the common stderr cases
                                if (is_out) {
                                    if (self.peek() == @as(u8, '&') and self.peekN(1) == @as(u8, '1') and fd == '2') {
                                        _ = self.advance();
                                        _ = self.advance();
                                        return self.makeTokenValue(.RedirectBoth, "2>&1");
                                    }
                                    if (self.peek() == @as(u8, '>')) {
                                        _ = self.advance();
                                        if (fd == '2') return self.makeTokenValue(.RedirectStderrAppend, "2>>");
                                        return self.makeTokenValue(.RedirectFd, fdOpStr(fd, ">>"));
                                    }
                                    if (self.peek() == @as(u8, '&')) {
                                        _ = self.advance(); // &
                                        return self.makeTokenValue(.RedirectFd, fdOpStr(fd, ">&"));
                                    }
                                    if (fd == '2') return self.makeTokenValue(.RedirectStderr, "2>");
                                    return self.makeTokenValue(.RedirectFd, fdOpStr(fd, ">"));
                                } else {
                                    if (self.peek() == @as(u8, '&')) {
                                        _ = self.advance(); // &
                                        return self.makeTokenValue(.RedirectFd, fdOpStr(fd, "<&"));
                                    }
                                    return self.makeTokenValue(.RedirectFd, fdOpStr(fd, "<"));
                                }
                            }
                            self.state = .word;
                            _ = self.advance();
                        },
                        else => {
                            self.state = .word;
                            _ = self.advance();
                        },
                    }
                },

                .word => {
                    if (c == null) {
                        self.brace_depth = 0;
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }

                    const ch = c.?;

                    // Handle braces within words (for brace expansion)
                    if (ch == '{') {
                        if (self.isBraceExpansion()) self.brace_depth += 1;
                        if (self.use_buf) self.bufAppend(ch);
                        _ = self.advance();
                        continue;
                    }
                    if (ch == '}') {
                        if (self.brace_depth > 0) {
                            self.brace_depth -= 1;
                            if (self.use_buf) self.bufAppend(ch);
                            _ = self.advance();
                            // If brace_depth is now 0, check if word continues
                            if (self.brace_depth == 0) {
                                if (self.peek()) |next| {
                                    // Word continues if next char is { (new brace group)
                                    // or a non-operator character
                                    if (next != '{' and isOperator(next)) {
                                        self.state = .normal;
                                        return self.makeToken(.Word);
                                    }
                                } else {
                                    self.state = .normal;
                                    return self.makeToken(.Word);
                                }
                            }
                            continue;
                        } else {
                            // Unmatched '}' inside a word is literal (bash: `a}`,
                            // `$x}`). The group-closing `}` is a separate word and
                            // never reaches this state. Ending the word here made
                            // the stray `}` a RightBrace that swallowed the rest
                            // of the line.
                            if (self.use_buf) self.bufAppend(ch);
                            _ = self.advance();
                            continue;
                        }
                    }

                    // Handle array assignment parens: continue collecting if inside array assign
                    if (ch == '(' and self.paren_depth > 0) {
                        self.paren_depth += 1;
                        if (self.use_buf) self.bufAppend(ch);
                        _ = self.advance();
                        continue;
                    }
                    if (ch == ')' and self.paren_depth > 0) {
                        self.paren_depth -= 1;
                        if (self.use_buf) self.bufAppend(ch);
                        _ = self.advance();
                        if (self.paren_depth == 0) {
                            // End of array assignment
                            self.state = .normal;
                            return self.makeToken(.Word);
                        }
                        continue;
                    }

                    // For other operators, only end word if not inside braces and not in array assignment
                    if (isOperator(ch) and self.brace_depth == 0 and self.paren_depth == 0) {
                        // Check for array assignment: var=(...)
                        // If current word ends with `=` and ch is `(`, start array assignment
                        if (ch == '(') {
                            const word_so_far = self.currentTokenValue();
                            if (word_so_far.len > 0 and word_so_far[word_so_far.len - 1] == '=') {
                                // Collect the whole `name=(...)` literal verbatim so the
                                // assignment evaluator sees raw quotes / substitutions.
                                return self.collectArrayLiteral();
                            }
                        }
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }

                    // Check for URL pattern: if we see :// transition to URL mode
                    if (ch == ':' and self.peekN(1) == @as(u8, '/') and self.peekN(2) == @as(u8, '/')) {
                        self.switchToBuf();
                        self.bufAppend(':');
                        _ = self.advance();
                        self.bufAppend('/');
                        _ = self.advance();
                        self.bufAppend('/');
                        _ = self.advance();
                        self.state = .url;
                        continue;
                    }

                    switch (ch) {
                        // quotes continue the word
                        '\'' => {
                            self.switchToBuf();
                            self.bufAppend(QUOTE_BEGIN);
                            self.state = .sq;
                            _ = self.advance();
                        },
                        '"' => {
                            self.switchToBuf();
                            self.bufAppend(QUOTE_BEGIN);
                            self.state = .dq;
                            _ = self.advance();
                        },
                        '$' => {
                            self.switchToBuf();
                            self.bufAppend('$');
                            self.state = .dollar;
                            _ = self.advance();
                        },
                        '`' => {
                            self.switchToBuf();
                            self.bufAppend('`');
                            self.state = .tick;
                            _ = self.advance();
                        },
                        '\\' => {
                            self.switchToBuf();
                            self.state = .esc;
                            _ = self.advance();
                        },
                        else => {
                            if (self.use_buf) self.bufAppend(ch);
                            _ = self.advance();
                        },
                    }
                },

                .sq => {
                    // single quote: literal until closing '
                    if (c == null) return error.UnterminatedString;
                    const ch = c.?;
                    if (ch == '\'') {
                        _ = self.advance();
                        self.bufAppend(QUOTE_END);
                        // check if word continues
                        if (self.peek()) |next| {
                            if (continuesWordAfterQuote(next)) {
                                self.state = .word;
                                continue;
                            }
                        }
                        self.state = .normal;
                        return self.finishQuoted(.String);
                    }
                    // Single-quoted '$' and '`' are literal, also when the
                    // quoted part is only one piece of a word.
                    switch (ch) {
                        '$' => self.bufAppend(LIT_DOLLAR),
                        '`' => self.bufAppend(LIT_BACKTICK),
                        else => self.bufAppend(ch),
                    }
                    _ = self.advance();
                },

                .dq => {
                    // double quote: process escapes and $
                    if (c == null) return error.UnterminatedString;
                    const ch = c.?;
                    switch (ch) {
                        '"' => {
                            _ = self.advance();
                            self.bufAppend(QUOTE_END);
                            // check if word continues
                            if (self.peek()) |next| {
                                if (continuesWordAfterQuote(next)) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            self.state = .normal;
                            return self.finishQuoted(.DoubleQuotedString);
                        },
                        '\\' => {
                            self.state = .dq_esc;
                            _ = self.advance();
                        },
                        '$' => {
                            self.state = .dq_dollar;
                            self.bufAppend('$');
                            _ = self.advance();
                        },
                        else => {
                            if (self.use_buf) self.bufAppend(ch);
                            _ = self.advance();
                        },
                    }
                },

                .dq_esc => {
                    if (c == null) return error.UnterminatedString;
                    const ch = c.?;
                    // In double quotes only \$ \` \" \\ (and \newline) are escapes; any
                    // other backslash is kept literally. Escaped $ and ` become sentinels
                    // so the expander leaves them literal.
                    switch (ch) {
                        '$' => self.bufAppend(LIT_DOLLAR),
                        '`' => self.bufAppend(LIT_BACKTICK),
                        '"', '\\' => self.bufAppend(ch),
                        '\n' => {}, // line continuation: drop
                        else => {
                            // Not a recognized escape: keep the backslash literally.
                            self.bufAppend('\\');
                            self.bufAppend(ch);
                        },
                    }
                    self.state = .dq;
                    _ = self.advance();
                },

                .dq_dollar => {
                    // inside double quote, saw $
                    if (c == null) {
                        self.state = .dq;
                        continue;
                    }
                    const ch = c.?;
                    switch (ch) {
                        '{' => {
                            self.bufAppend('{');
                            // ${...} counts its own braces; keep the enclosing
                            // brace-expansion depth ({${x},c}, {"${x}",c}) to restore.
                            self.outer_brace_depth = self.brace_depth;
                            self.brace_depth = 1;
                            self.state = .dq_dollar_brace;
                            _ = self.advance();
                        },
                        '(' => {
                            self.bufAppend('(');
                            self.paren_depth = 1;
                            self.sub_quote = 0;
                            self.sub_esc = false;
                            self.state = .dq_dollar_paren;
                            _ = self.advance();
                        },
                        'a'...'z', 'A'...'Z', '_' => {
                            // Named variable inside double quotes: the closing quote (or
                            // any non-name char) ends the name. Wrap as ${name} so the
                            // boundary survives quote-stripping (e.g. "$x"c -> ${x}c, not $xc).
                            // A '$' was already appended by the .dq state.
                            self.bufAppend('{');
                            self.bufAppend(ch);
                            _ = self.advance();
                            while (self.peek()) |nc| {
                                if (std.ascii.isAlphanumeric(nc) or nc == '_') {
                                    self.bufAppend(nc);
                                    _ = self.advance();
                                } else break;
                            }
                            self.bufAppend('}');
                            self.state = .dq;
                        },
                        '?', '!', '#', '*', '@', '-', '0'...'9' => {
                            // Single-char special parameters: boundary is implicit (one char).
                            self.bufAppend(ch);
                            _ = self.advance();
                            self.state = .dq;
                        },
                        else => self.state = .dq,
                    }
                },

                .dq_dollar_brace => {
                    if (c == null) return error.UnterminatedExpansion;
                    const ch = c.?;
                    self.bufAppend(ch);
                    if (ch == '{') self.brace_depth += 1;
                    if (ch == '}') {
                        self.brace_depth -= 1;
                        if (self.brace_depth == 0) {
                            self.brace_depth = self.outer_brace_depth;
                            self.state = .dq;
                        }
                    }
                    _ = self.advance();
                },

                .dq_dollar_paren => {
                    if (c == null) return error.UnterminatedExpansion;
                    const ch = c.?;
                    self.bufAppend(ch);
                    if (self.parenBodyQuoted(ch)) {
                        _ = self.advance();
                        continue;
                    }
                    if (ch == '(') self.paren_depth += 1;
                    if (ch == ')') {
                        self.paren_depth -= 1;
                        if (self.paren_depth == 0) self.state = .dq;
                    }
                    _ = self.advance();
                },

                .dollar => {
                    // unquoted $
                    if (c == null) {
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }
                    const ch = c.?;
                    switch (ch) {
                        '\'' => {
                            // $'...' ANSI-C quoting: process C escapes, produce literal bytes.
                            // Copy any word prefix but drop the '$' itself.
                            if (!self.use_buf) {
                                const prefix = self.input[self.token_start .. self.pos - 1];
                                @memcpy(self.buf[self.buf_idx][0..prefix.len], prefix);
                                self.buf_len = prefix.len;
                                self.use_buf = true;
                            } else if (self.buf_len > 0 and self.buf[self.buf_idx][self.buf_len - 1] == '$') {
                                self.buf_len -= 1;
                            }
                            self.bufAppend(QUOTE_BEGIN);
                            self.dsq_mark = self.buf_len;
                            self.state = .dollar_sq;
                            _ = self.advance();
                        },
                        '{' => {
                            self.bufAppend('{');
                            // ${...} counts its own braces; keep the enclosing
                            // brace-expansion depth ({${x},c}, {"${x}",c}) to restore.
                            self.outer_brace_depth = self.brace_depth;
                            self.brace_depth = 1;
                            self.state = .dollar_brace;
                            _ = self.advance();
                        },
                        '(' => {
                            self.bufAppend('(');
                            if (self.peekN(1) == @as(u8, '(')) {
                                _ = self.advance();
                                self.bufAppend('(');
                                self.paren_depth = 2;
                                self.state = .dollar_dparen;
                            } else {
                                self.paren_depth = 1;
                                self.sub_quote = 0;
                                self.sub_esc = false;
                                self.state = .dollar_paren;
                            }
                            _ = self.advance();
                        },
                        'a'...'z', 'A'...'Z', '_' => {
                            self.bufAppend(ch);
                            _ = self.advance();
                            while (self.peek()) |nc| {
                                if (std.ascii.isAlphanumeric(nc) or nc == '_') {
                                    self.bufAppend(nc);
                                    _ = self.advance();
                                } else break;
                            }
                            // check if word continues. Inside an array assignment
                            // (paren_depth > 0) keep collecting so the closing ')'
                            // reaches the word state — else `a=($x)` ended early as
                            // the literal word "a=($x".
                            if (self.peek()) |next| {
                                if (continuesWordAfterQuote(next) or self.paren_depth > 0) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            self.state = .normal;
                            return self.makeToken(.Word);
                        },
                        '?', '!', '#', '$', '*', '@', '-', '0'...'9' => {
                            self.bufAppend(ch);
                            _ = self.advance();
                            if (self.peek()) |next| {
                                if (continuesWordAfterQuote(next) or self.paren_depth > 0) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            self.state = .normal;
                            return self.makeToken(.Word);
                        },
                        else => {
                            // lone $
                            if (!isOperator(ch)) {
                                self.state = .word;
                            } else {
                                self.state = .normal;
                                return self.makeToken(.Word);
                            }
                        },
                    }
                },

                .dollar_brace => {
                    if (c == null) return error.UnterminatedExpansion;
                    const ch = c.?;
                    self.bufAppend(ch);
                    if (ch == '{') self.brace_depth += 1;
                    if (ch == '}') {
                        self.brace_depth -= 1;
                        if (self.brace_depth == 0) {
                            self.brace_depth = self.outer_brace_depth;
                            _ = self.advance();
                            // Inside an array assignment keep collecting so ')'
                            // reaches the word state (a=(${HOME}) must not end early).
                            if (self.peek()) |next| {
                                if (continuesWordAfterQuote(next) or self.paren_depth > 0) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            self.state = .normal;
                            return self.makeToken(.Word);
                        }
                    }
                    _ = self.advance();
                },

                .dollar_paren => {
                    if (c == null) return error.UnterminatedExpansion;
                    const ch = c.?;
                    self.bufAppend(ch);
                    if (self.parenBodyQuoted(ch)) {
                        _ = self.advance();
                        continue;
                    }
                    if (ch == '(') self.paren_depth += 1;
                    if (ch == ')') {
                        self.paren_depth -= 1;
                        if (self.paren_depth == 0) {
                            _ = self.advance();
                            if (self.peek()) |next| {
                                if (continuesWordAfterQuote(next)) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            self.state = .normal;
                            return self.makeToken(.Word);
                        }
                    }
                    _ = self.advance();
                },

                .dollar_dparen => {
                    // $(( arithmetic ))
                    if (c == null) return error.UnterminatedExpansion;
                    const ch = c.?;
                    self.bufAppend(ch);
                    if (ch == '(') self.paren_depth += 1;
                    if (ch == ')') {
                        self.paren_depth -= 1;
                        if (self.paren_depth == 0) {
                            _ = self.advance();
                            if (self.peek()) |next| {
                                if (continuesWordAfterQuote(next)) {
                                    self.state = .word;
                                    continue;
                                }
                            }
                            self.state = .normal;
                            return self.makeToken(.Word);
                        }
                    }
                    _ = self.advance();
                },

                .dollar_sq => {
                    // $'...' ANSI-C quoting: decode C escape sequences into literal bytes.
                    if (c == null) return error.UnterminatedString;
                    const ch = c.?;
                    if (ch == '\'') {
                        _ = self.advance();
                        const continues = if (self.peek()) |next| continuesWordAfterQuote(next) else false;
                        // A whole-word $'...' is a plain literal token: drop the
                        // opening marker and keep the decoded bytes as they are,
                        // so $'\x01'..$'\x04' are data, not sentinels.
                        if (!continues and self.dsq_mark == 1) {
                            const b = self.buf[self.buf_idx][0..self.buf_len];
                            std.mem.copyForwards(u8, b[0 .. b.len - 1], b[1..]);
                            self.buf_len -= 1;
                            self.state = .normal;
                            return self.makeToken(.String);
                        }
                        // In a mixed word the decoded text is literal: its '$'
                        // and '`' are not expansions, the region is quoted for
                        // splitting/globbing, and any decoded control byte in
                        // 0x01..0x05 is escaped as `(LIT_CTRL, byte + 0x40)` so
                        // it cannot collide with the internal sentinels.
                        const buf = self.buf[self.buf_idx];
                        var extra: usize = 0;
                        for (buf[self.dsq_mark..self.buf_len]) |byte| {
                            if (byte >= LIT_DOLLAR and byte <= LIT_CTRL) extra += 1;
                        }
                        if (extra > 0 and self.buf_len + extra <= buf.len) {
                            var src_i = self.buf_len;
                            var dst_i = self.buf_len + extra;
                            self.buf_len = dst_i;
                            while (src_i > self.dsq_mark) {
                                src_i -= 1;
                                const byte = buf[src_i];
                                if (byte >= LIT_DOLLAR and byte <= LIT_CTRL) {
                                    dst_i -= 2;
                                    buf[dst_i] = LIT_CTRL;
                                    buf[dst_i + 1] = byte + 0x40;
                                } else {
                                    dst_i -= 1;
                                    buf[dst_i] = if (byte == '$') LIT_DOLLAR else if (byte == '`') LIT_BACKTICK else byte;
                                }
                            }
                        } else {
                            for (buf[self.dsq_mark..self.buf_len]) |*b| {
                                if (b.* == '$') b.* = LIT_DOLLAR else if (b.* == '`') b.* = LIT_BACKTICK;
                            }
                        }
                        self.bufAppend(QUOTE_END);
                        if (self.peek()) |next| {
                            if (continuesWordAfterQuote(next)) {
                                self.state = .word;
                                continue;
                            }
                        }
                        self.state = .normal;
                        return self.finishQuoted(.String);
                    }
                    if (ch == '\\') {
                        _ = self.advance();
                        const esc = parseEscape(self.input[self.pos..], .dollar_sq);
                        self.bufAppendSlice(esc.slice());
                        var k: usize = 0;
                        while (k < esc.len) : (k += 1) _ = self.advance();
                        continue;
                    }
                    self.bufAppend(ch);
                    _ = self.advance();
                },

                .tick => {
                    if (c == null) return error.UnterminatedString;
                    const ch = c.?;
                    if (self.use_buf) self.bufAppend(ch);
                    if (ch == '`') {
                        _ = self.advance();
                        if (self.peek()) |next| {
                            if (continuesWordAfterQuote(next)) {
                                self.state = .word;
                                continue;
                            }
                        }
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }
                    if (ch == '\\') {
                        self.state = .tick_esc;
                    }
                    _ = self.advance();
                },

                .tick_esc => {
                    if (c == null) return error.UnterminatedString;
                    if (self.use_buf) self.bufAppend(c.?);
                    self.state = .tick;
                    _ = self.advance();
                },

                .esc => {
                    // backslash escape
                    if (c == null) {
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }
                    const ch = c.?;
                    if (ch == '\n') {
                        // line continuation - skip backslash-newline
                        _ = self.advance();
                        if (self.use_buf) {
                            // already building a token in buffer, continue in word mode
                            self.state = .word;
                        } else if (self.pos > self.token_start + 2) {
                            // had content before backslash, need to use buffer
                            // copy content without the backslash
                            const content = self.input[self.token_start .. self.pos - 2];
                            @memcpy(self.buf[self.buf_idx][0..content.len], content);
                            self.buf_len = content.len;
                            self.use_buf = true;
                            self.state = .word;
                        } else {
                            // backslash-newline at start, just skip and restart
                            self.state = .normal;
                        }
                    } else {
                        // A backslash escapes the next char, making it literal. We build
                        // into the buffer, dropping the backslash itself. Chars that would
                        // otherwise trigger later expansion ($, `) are emitted as sentinels
                        // so the expander leaves them literal.
                        if (!self.use_buf) {
                            // Copy any word prefix, excluding the backslash (which sits at
                            // pos-1, since it was already consumed on entry to .esc).
                            const prefix = self.input[self.token_start .. self.pos - 1];
                            @memcpy(self.buf[self.buf_idx][0..prefix.len], prefix);
                            self.buf_len = prefix.len;
                            self.use_buf = true;
                        }
                        switch (ch) {
                            '$' => self.bufAppend(LIT_DOLLAR),
                            '`' => self.bufAppend(LIT_BACKTICK),
                            // A backslash-quoted character that brace expansion,
                            // globbing or splitting would otherwise act on is
                            // marked as a one-byte quoted region (`\{a,b\}`, `\*`).
                            '{', '}', ',', '*', '?', '[', ']', '~', ' ', '\t' => {
                                self.bufAppend(QUOTE_BEGIN);
                                self.bufAppend(ch);
                                self.bufAppend(QUOTE_END);
                            },
                            else => self.bufAppend(ch),
                        }
                        self.state = .word;
                        _ = self.advance();
                    }
                },

                .comment => {
                    if (c == null or c.? == '\n') {
                        self.state = .normal;
                        // don't emit comment as token, just skip
                        continue;
                    }
                    _ = self.advance();
                },

                .url => {
                    // URL mode: allow &, ?, =, etc. until whitespace or shell-specific operators
                    if (c == null) {
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }
                    const ch = c.?;
                    // End URL on whitespace or shell operators that wouldn't appear in URLs
                    if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '|' or
                        ch == ';' or ch == '(' or ch == ')' or ch == '<' or
                        ch == '>' or ch == '`' or ch == '"' or ch == '\'')
                    {
                        self.state = .normal;
                        return self.makeToken(.Word);
                    }
                    // Allow all other chars including & ? = # etc.
                    self.bufAppend(ch);
                    _ = self.advance();
                },
            }
        }
    }

    fn switchToBuf(self: *Self) void {
        if (!self.use_buf) {
            // Copy the token accumulated so far into the buffer, which init
            // sized past any token this input can produce.
            const current = self.input[self.token_start..self.pos];
            @memcpy(self.buf[self.buf_idx][0..current.len], current);
            self.buf_len = current.len;
            self.use_buf = true;
        }
    }

    /// Get the current token value being built (for lookahead checks)
    fn currentTokenValue(self: *Self) []const u8 {
        if (self.use_buf) {
            return self.buf[self.buf_idx][0..self.buf_len];
        } else {
            return self.input[self.token_start..self.pos];
        }
    }

    /// Check if current position starts a brace expansion pattern like {a,b} or {1..5}
    /// vs command grouping { cmd; } (which has whitespace after {)
    fn isBraceExpansion(self: *Self) bool {
        // Look ahead from current position (which is at '{')
        var i = self.pos + 1;
        var depth: u32 = 1;
        var has_comma_or_range = false;

        // Command grouping: { must be followed by whitespace
        // Brace expansion: { is followed by content directly
        if (i < self.input.len and (self.input[i] == ' ' or self.input[i] == '\t' or self.input[i] == '\n')) {
            return false; // command grouping
        }

        while (i < self.input.len and depth > 0) {
            const c = self.input[i];
            switch (c) {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0 and has_comma_or_range) return true;
                },
                ',' => {
                    if (depth == 1) has_comma_or_range = true;
                },
                '.' => {
                    // Check for .. range pattern
                    if (depth == 1 and i + 1 < self.input.len and self.input[i + 1] == '.') {
                        has_comma_or_range = true;
                    }
                },
                // Shell operators that indicate command grouping, not brace expansion
                ' ', '\t', '\n', ';', '|', '&' => {
                    if (depth == 1) return false;
                },
                else => {},
            }
            i += 1;
        }

        return has_comma_or_range;
    }
};

// Operator check using lookup table - faster than switch for hot path
const operator_table: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for ([_]u8{ ' ', '\t', '\n', '|', '&', ';', '(', ')', '<', '>', '{', '}' }) |c| {
        table[c] = true;
    }
    break :blk table;
};

inline fn isOperator(c: u8) bool {
    return operator_table[c];
}

/// After a closing quote or an expansion, does the word go on? '{' and '}' are only special
/// as separate reserved words; glued to a quote they are word characters
/// (`'host'{s,name}`, `{x,"y z"}`). Treating them as operators here ended
/// the word and the stray `}` swallowed the rest of the line.
inline fn continuesWordAfterQuote(c: u8) bool {
    return !isOperator(c) or c == '{' or c == '}';
}

/// The four escape dialects bash implements. They agree on the common
/// sequences (\n \t \r \a \b \e \E \f \v \\ \xHH \uHHHH \UHHHHHHHH) and
/// differ only in the octal form, \c, and \' \" \? — verified against bash 5:
///   echo -e         octal \0nnn;         \c stops all output;  \' \" \? stay literal
///   printf format   octal \nnn;          \c stays literal;     \' \" \? drop the backslash
///   printf %b       octal \0nnn or \nnn; \c stops;             \' \" \? stay literal
///   dollar_sq ($'') octal \nnn;          \c stays literal;     \' \" \? drop the backslash
pub const EscapeMode = enum { echo, printf_format, printf_b, dollar_sq };

pub const EscapeResult = struct {
    bytes: [4]u8 = .{ 0, 0, 0, 0 },
    byte_len: u3 = 0,
    len: usize, // input bytes consumed AFTER the backslash
    stop: bool = false, // \c: suppress all further output

    pub inline fn slice(self: *const EscapeResult) []const u8 {
        return self.bytes[0..self.byte_len];
    }

    inline fn single(b: u8, consumed: usize) EscapeResult {
        return .{ .bytes = .{ b, 0, 0, 0 }, .byte_len = 1, .len = consumed };
    }
};

/// Decode one backslash escape. `s` is the text immediately following a
/// backslash. An unrecognized (or trailing) escape returns {'\\', len=0}:
/// the caller emits the backslash and continues at the next byte, which
/// reproduces the input literally — exactly what bash does.
///
/// Invalid Unicode scalar values (surrogates U+D800..U+DFFF and >U+10FFFF)
/// fail closed and stay literal (RFC 3629), diverging from bash's legacy
/// RFC 2279 / silent-drop encoding.
///
/// This is the ONLY escape decoder; $'...', echo (builtin + fast path),
/// and printf all route through it so the dialects can never drift apart again.
pub fn parseEscape(s: []const u8, mode: EscapeMode) EscapeResult {
    const literal = EscapeResult.single('\\', 0);
    if (s.len == 0) return literal;
    switch (s[0]) {
        'n' => return EscapeResult.single('\n', 1),
        't' => return EscapeResult.single('\t', 1),
        'r' => return EscapeResult.single('\r', 1),
        'a' => return EscapeResult.single(0x07, 1),
        'b' => return EscapeResult.single(0x08, 1),
        'e', 'E' => return EscapeResult.single(0x1b, 1),
        'f' => return EscapeResult.single(0x0c, 1),
        'v' => return EscapeResult.single(0x0b, 1),
        '\\' => return EscapeResult.single('\\', 1),
        'c' => return if (mode == .printf_format or mode == .dollar_sq)
            literal
        else
            .{ .len = 1, .stop = true },
        '\'', '"', '?' => return if (mode == .printf_format or mode == .dollar_sq)
            EscapeResult.single(s[0], 1)
        else
            literal,
        'x' => {
            // \xH or \xHH — one or two hex digits, else literal. Overflow wraps
            // (mod 256), matching bash.
            var val: u8 = 0;
            var n: usize = 0;
            while (n < 2 and 1 + n < s.len) : (n += 1) {
                const d = std.fmt.charToDigit(s[1 + n], 16) catch break;
                val = val *% 16 +% d;
            }
            if (n == 0) return literal;
            return EscapeResult.single(val, 1 + n);
        },
        'u', 'U' => {
            // \uH..\uHHHH or \UH..\UHHHHHHHH — up to 4 or 8 hex digits, else literal.
            const max_digits: usize = if (s[0] == 'u') 4 else 8;
            var cp: u32 = 0;
            var n: usize = 0;
            while (n < max_digits and 1 + n < s.len) : (n += 1) {
                const d = std.fmt.charToDigit(s[1 + n], 16) catch break;
                cp = (cp << 4) | d;
            }
            if (n == 0 or cp > 0x10FFFF) return literal;
            var buf: [4]u8 = .{ 0, 0, 0, 0 };
            const byte_len = std.unicode.utf8Encode(@intCast(cp), &buf) catch return literal;
            return .{ .bytes = buf, .byte_len = byte_len, .len = 1 + n };
        },
        '0'...'7' => {
            // Octal. The dialects differ only in the leading '0' (see above);
            // up to 3 value digits either way, wrapping mod 256 like bash.
            var i: usize = 0;
            switch (mode) {
                .echo => {
                    if (s[0] != '0') return literal;
                    i = 1;
                },
                .printf_b => {
                    if (s[0] == '0') i = 1;
                },
                .printf_format, .dollar_sq => {},
            }
            var val: u8 = 0;
            var n: usize = 0;
            while (n < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : (n += 1) {
                val = val *% 8 +% (s[i] - '0');
                i += 1;
            }
            return EscapeResult.single(val, i);
        },
        else => return literal,
    }
}

// Fast keyword classification using length-based dispatch
// minimize comparisons by filtering on length first
fn classifyWord(word: []const u8) TokenType {
    return switch (word.len) {
        2 => {
            if (word[0] == 'i') {
                if (word[1] == 'f') return .If;
                if (word[1] == 'n') return .In;
            }
            if (word[0] == 'd' and word[1] == 'o') return .Do;
            if (word[0] == 'f' and word[1] == 'i') return .Fi;
            return .Word;
        },
        3 => {
            if (word[0] == 'f' and word[1] == 'o' and word[2] == 'r') return .For;
            return .Word;
        },
        4 => {
            // Copy to aligned buffer for fast comparison
            var buf: [4]u8 align(4) = undefined;
            @memcpy(&buf, word[0..4]);
            const w = @as(*const u32, @ptrCast(&buf)).*;
            if (w == @as(u32, @bitCast([4]u8{ 't', 'h', 'e', 'n' }))) return .Then;
            if (w == @as(u32, @bitCast([4]u8{ 'e', 'l', 's', 'e' }))) return .Else;
            if (w == @as(u32, @bitCast([4]u8{ 'e', 'l', 'i', 'f' }))) return .Elif;
            if (w == @as(u32, @bitCast([4]u8{ 'c', 'a', 's', 'e' }))) return .Case;
            if (w == @as(u32, @bitCast([4]u8{ 'e', 's', 'a', 'c' }))) return .Esac;
            if (w == @as(u32, @bitCast([4]u8{ 'd', 'o', 'n', 'e' }))) return .Done;
            return .Word;
        },
        5 => {
            // First 4 chars comparison + check 5th
            var buf: [4]u8 align(4) = undefined;
            @memcpy(&buf, word[0..4]);
            const w4 = @as(*const u32, @ptrCast(&buf)).*;
            if (w4 == @as(u32, @bitCast([4]u8{ 'w', 'h', 'i', 'l' })) and word[4] == 'e') return .While;
            if (w4 == @as(u32, @bitCast([4]u8{ 'u', 'n', 't', 'i' })) and word[4] == 'l') return .Until;
            return .Word;
        },
        6 => {
            var buf: [4]u8 align(4) = undefined;
            @memcpy(&buf, word[0..4]);
            const w4 = @as(*const u32, @ptrCast(&buf)).*;
            if (w4 == @as(u32, @bitCast([4]u8{ 's', 'e', 'l', 'e' })) and word[4] == 'c' and word[5] == 't') return .Select;
            return .Word;
        },
        8 => {
            // Check first char quickly, then do full comparison
            if (word[0] == 'f') {
                var buf: [8]u8 align(4) = undefined;
                @memcpy(&buf, word[0..8]);
                const w1 = @as(*const u32, @ptrCast(&buf)).*;
                const w2 = @as(*const u32, @ptrCast(buf[4..8])).*;
                if (w1 == @as(u32, @bitCast([4]u8{ 'f', 'u', 'n', 'c' })) and
                    w2 == @as(u32, @bitCast([4]u8{ 't', 'i', 'o', 'n' }))) return .Function;
            }
            return .Word;
        },
        else => .Word,
    };
}

test "parseEscape unicode boundaries, caps, and invalid scalars" {
    const cases = [_]struct { in: []const u8, out: []const u8, consumed: usize }{
        .{ .in = "u0000", .out = "\x00", .consumed = 5 },
        .{ .in = "u007f", .out = "\x7f", .consumed = 5 },
        .{ .in = "u0080", .out = "\xc2\x80", .consumed = 5 },
        .{ .in = "u07ff", .out = "\xdf\xbf", .consumed = 5 },
        .{ .in = "u0800", .out = "\xe0\xa0\x80", .consumed = 5 },
        .{ .in = "u0e01", .out = "ก", .consumed = 5 },
        .{ .in = "ud7ff", .out = "\xed\x9f\xbf", .consumed = 5 },
        .{ .in = "ue000", .out = "\xee\x80\x80", .consumed = 5 },
        .{ .in = "uffff", .out = "\xef\xbf\xbf", .consumed = 5 },
        .{ .in = "U00010000", .out = "\xf0\x90\x80\x80", .consumed = 9 },
        .{ .in = "U0001f980", .out = "🦀", .consumed = 9 },
        .{ .in = "U0010ffff", .out = "\xf4\x8f\xbf\xbf", .consumed = 9 },
        .{ .in = "u41", .out = "A", .consumed = 3 },
        .{ .in = "U1f980", .out = "🦀", .consumed = 6 },
        .{ .in = "u00411", .out = "A", .consumed = 5 },
        .{ .in = "U000000411", .out = "A", .consumed = 9 },
        .{ .in = "u", .out = "\\", .consumed = 0 },
        .{ .in = "uZ", .out = "\\", .consumed = 0 },
        .{ .in = "U", .out = "\\", .consumed = 0 },
        .{ .in = "UZ", .out = "\\", .consumed = 0 },
        .{ .in = "uD800", .out = "\\", .consumed = 0 },
        .{ .in = "uDFFF", .out = "\\", .consumed = 0 },
        .{ .in = "U00110000", .out = "\\", .consumed = 0 },
        .{ .in = "UFFFFFFFF", .out = "\\", .consumed = 0 },
    };
    const modes = [_]EscapeMode{ .echo, .printf_format, .printf_b, .dollar_sq };
    for (modes) |mode| {
        for (cases) |tc| {
            const res = parseEscape(tc.in, mode);
            try std.testing.expectEqualSlices(u8, tc.out, res.slice());
            try std.testing.expectEqual(tc.consumed, res.len);
            try std.testing.expect(!res.stop);
        }
    }
}

test "parseEscape mode-specific dialects" {
    try std.testing.expect(parseEscape("c", .echo).stop);
    try std.testing.expect(parseEscape("c", .printf_b).stop);
    try std.testing.expectEqual(@as(usize, 0), parseEscape("c", .printf_format).len);
    try std.testing.expectEqual(@as(usize, 0), parseEscape("c", .dollar_sq).len);

    try std.testing.expectEqualSlices(u8, "'", parseEscape("'", .printf_format).slice());
    try std.testing.expectEqualSlices(u8, "'", parseEscape("'", .dollar_sq).slice());
    try std.testing.expectEqual(@as(usize, 0), parseEscape("'", .echo).len);
    try std.testing.expectEqual(@as(usize, 0), parseEscape("'", .printf_b).len);

    try std.testing.expectEqualSlices(u8, "\\", parseEscape("101", .echo).slice());
    try std.testing.expectEqualSlices(u8, "A", parseEscape("0101", .echo).slice());
    try std.testing.expectEqualSlices(u8, "A", parseEscape("101", .printf_format).slice());
    try std.testing.expectEqualSlices(u8, "A", parseEscape("101", .printf_b).slice());
    try std.testing.expectEqualSlices(u8, "A", parseEscape("0101", .printf_b).slice());
    try std.testing.expectEqualSlices(u8, "A", parseEscape("101", .dollar_sq).slice());
}

test "Lexer decodes unicode escapes in dollar-single quotes" {
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "$'\\u0e01'", .want = "ก" },
        .{ .src = "$'\\U0001f980'", .want = "🦀" },
        .{ .src = "$'\\u41'", .want = "A" },
        .{ .src = "$'\\u00411'", .want = "A1" },
        .{ .src = "$'\\u0027'", .want = "'" },
        .{ .src = "$'\\u'", .want = "\\u" },
        .{ .src = "$'\\uD800'", .want = "\\uD800" },
        .{
            .src = "x$'\\u0024a\\u0001'y",
            .want = &[_]u8{ 'x', QUOTE_BEGIN, LIT_DOLLAR, 'a', LIT_CTRL, 'A', QUOTE_END, 'y' },
        },
    };
    for (cases) |tc| {
        var lex = try Lexer.init(tc.src, std.testing.allocator);
        defer lex.deinit();
        const tok = try lex.nextToken();
        try std.testing.expectEqualSlices(u8, tc.want, tok.value);
    }
}
