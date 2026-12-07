// parser.zig - typestate parser with bounds checking

const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");

// parser state machine - makes invalid states unrepresentable
pub const parserstate = enum {
    initial,
    hascurrent,
    hasboth,
    complete,
    error_state,
};

pub const parsererror = error{
    UnexpectedToken,
    UnexpectedEof,
    InvalidSyntax,
    ParserFinished,
    InvalidParserState,
    OutOfMemory,
    ExpansionTooLong,
    UnterminatedParameterExpansion,
    SubstitutionTooLong,
    UnterminatedCommandSubstitution,
    StringTooLong,
    UnterminatedString,
    UnterminatedExpansion,
    NumberTooLong,
    TokenTooLong,
    EmptyToken,
    TooManyCommands,
    TooManyPipelineCommands,
    TooManyArguments,
    EmptyCommand,
    EmptyInput,
    InvalidPipeline,
    EmptySubshell,
    AstTooComplex,
    ParseTooDeep,
    TooManyChildren,
    RecursionLimitExceeded,
} || types.SecurityError;

// typestate-based parser
pub const Parser = struct {
    lexer: lexer.Lexer,
    builder: ast.AstBuilder,
    state: parserstate,
    current_token: lexer.Token,
    peek_token: lexer.Token,
    recursion_depth: types.RecursionDepth,
    /// Length of the text being parsed. Every list item — command, pipeline
    /// stage, argument — consumes at least one input byte, so this bounds each
    /// construct's count without rejecting anything a real program can contain.
    /// The bound that actually limits work is `MAX_COMMAND_LENGTH` on the input.
    source_len: usize,

    const Self = @This();

    pub fn init(input: []const u8, allocator: std.mem.Allocator) !Self {
        var lex = try lexer.Lexer.init(input, allocator);
        errdefer lex.deinit();

        return Self{
            .lexer = lex,
            // A node costs at least one input byte to write, so the input length
            // is the tightest bound that cannot reject a real program; the
            // multiple is a defensive margin over that floor, not a limit.
            .builder = ast.AstBuilder.init(allocator, input.len * 2 + 1024),
            .source_len = input.len,
            .state = .initial,
            .current_token = lexer.Token.EMPTY,
            .peek_token = lexer.Token.EMPTY,
            .recursion_depth = 0,
        };
    }

    /// A case pattern keeps its token's quoting: `"*"` and `'['` match
    /// literally, so the node type must say they were quoted.
    fn patternNode(self: *Self, tok: lexer.Token) !*const ast.AstNode {
        return switch (tok.ty) {
            .DoubleQuotedString => self.builder.createdoublequoted(tok.value, tok.line, tok.column),
            .String => self.builder.createstring(tok.value, tok.line, tok.column),
            else => self.builder.createword(tok.value, tok.line, tok.column),
        };
    }

    pub fn deinit(self: *Self) void {
        self.lexer.deinit();
        self.builder.deinit();
    }

    // state-safe token advancement
    pub fn nextToken(self: *Self) !void {
        switch (self.state) {
            .initial => {
                self.current_token = try self.lexer.nextToken();
                self.peek_token = try self.lexer.nextToken();
                self.state = .hasboth;
            },
            .hasboth => {
                self.current_token = self.peek_token;
                self.peek_token = try self.lexer.nextToken();
            },
            .complete, .error_state => return error.ParserFinished,
            else => return error.InvalidParserState,
        }
    }

    // main parsing entry point with security checks
    pub fn parse(self: *Self) !*const ast.AstNode {
        // prime the parser
        try self.nextToken();

        // Comments are already stripped by the lexer. A script or `-c` string
        // containing only whitespace/newlines/comments is a valid no-op (status 0
        // in POSIX/bash), whereas an empty compound body (`if true; then`) stays
        // a syntax error inside parsecommandlist().
        while (self.current_token.ty == .NewLine) {
            try self.nextToken();
        }
        if (self.current_token.ty == .Eof) {
            self.state = .complete;
            return self.builder.createnode(.list, "", &[_]*const ast.AstNode{}, self.current_token.line, self.current_token.column);
        }

        const root = try self.parsecommandlist();

        // parsecommandlist stops on closing tokens (')', '}', 'fi', 'done',
        // 'esac', ';;', ...) so compound commands can share it. At top level
        // any token remaining after the list is unmatched and a syntax error.
        if (self.current_token.ty != .Eof) {
            return error.UnexpectedToken;
        }

        self.state = .complete;

        // validate the resulting ast for security
        try ast.validateast(root);

        return root;
    }

    fn parsecommandlist(self: *Self) parsererror!*const ast.AstNode {
        if (self.state != .hasboth) return error.InvalidParserState;

        var commands = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 32);

        while (self.current_token.ty != .Eof) {
            // skip blank lines (leading or consecutive ';' is a syntax error in POSIX/bash)
            if (self.current_token.ty == .NewLine) {
                try self.nextToken();
                continue;
            }

            // stop at control structure closing keywords
            switch (self.current_token.ty) {
                .Done, .Fi, .Else, .Elif, .Esac, .Then, .RightBrace, .RightParen, .DoubleSemi => break,
                else => {},
            }

            // prevent dos via massive command lists
            if (commands.items.len >= self.source_len) {
                return error.TooManyCommands;
            }

            var cmd = try self.parseandor();

            // handle & (background) - acts as both modifier AND separator
            if (self.current_token.ty == .Background) {
                const line = self.current_token.line;
                const column = self.current_token.column;
                try self.nextToken(); // consume &
                cmd = try self.builder.createbackground(cmd, line, column);
                // & acts as separator, no further separator check needed
            } else if (self.current_token.ty == .Semicolon or self.current_token.ty == .NewLine) {
                // explicit separator
                try self.nextToken();
            } else {
                // no separator - must be at EOF or closing keyword
                switch (self.current_token.ty) {
                    .Eof, .Done, .Fi, .Else, .Elif, .Esac, .Then, .RightBrace, .RightParen, .DoubleSemi => {},
                    else => return error.UnexpectedToken, // syntax error: missing separator
                }
            }

            // single append point - all paths lead here
            try commands.append(self.builder.arena.allocator(), cmd);
        }

        if (commands.items.len == 0) {
            return if (self.current_token.ty == .Eof) error.EmptyInput else error.UnexpectedToken;
        }

        if (commands.items.len == 1) {
            return commands.items[0];
        }

        return self.builder.createlist(
            commands.items,
            commands.items[0].line,
            commands.items[0].column,
        );
    }

    // and-or list: pipelines joined by && / ||. POSIX gives these operators
    // EQUAL precedence and LEFT associativity, so parse them in one flat loop.
    fn parseandor(self: *Self) parsererror!*const ast.AstNode {
        var left = try self.parsepipeline();

        while (self.current_token.ty == .And or self.current_token.ty == .Or) {
            const is_and = self.current_token.ty == .And;
            const op_line = self.current_token.line;
            const op_column = self.current_token.column;
            try self.nextToken(); // consume && or ||

            // newlines are allowed after && / || (continuation)
            while (self.current_token.ty == .NewLine) try self.nextToken();

            const right = try self.parsepipeline();
            left = if (is_and)
                try self.builder.createlogicaland(left, right, op_line, op_column)
            else
                try self.builder.createlogicalor(left, right, op_line, op_column);
        }

        return left;
    }

    fn parsepipeline(self: *Self) parsererror!*const ast.AstNode {
        // leading `!` negates the pipeline's exit status
        var negate = false;
        while (self.current_token.ty == .Word and
            self.current_token.value.len == 1 and self.current_token.value[0] == '!')
        {
            negate = !negate;
            try self.nextToken(); // consume '!'
        }

        var pipeline_commands = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 32);

        // Parse first command
        const first_cmd = try self.parsecommand();
        try pipeline_commands.append(self.builder.arena.allocator(), first_cmd);

        // Parse additional commands connected by pipes
        while (self.current_token.ty == .Pipe) {
            try self.nextToken(); // consume pipe token

            if (pipeline_commands.items.len >= self.source_len) {
                return error.TooManyPipelineCommands;
            }

            const next_cmd = try self.parsecommand();
            try pipeline_commands.append(self.builder.arena.allocator(), next_cmd);
        }

        // Create result (pipeline or single command)
        const result = if (pipeline_commands.items.len == 1)
            pipeline_commands.items[0]
        else
            try self.builder.createpipeline(
                pipeline_commands.items,
                pipeline_commands.items[0].line,
                pipeline_commands.items[0].column,
            );

        // Note: & is handled in parsecommandlist as it acts as separator
        if (negate) {
            return self.builder.createnegate(result, result.line, result.column);
        }
        return result;
    }

    /// Parse a compound command (and any trailing redirections attached to it),
    /// or return null when the current token does not start one.
    fn parsecompound(self: *Self) parsererror!?*const ast.AstNode {
        const compound = switch (self.current_token.ty) {
            .If => try self.parseif(),
            .While => try self.parsewhile(),
            .Until => try self.parseuntil(),
            .For => try self.parsefor(),
            .Select => try self.parseselect(),
            .Case => try self.parsecase(),
            .LeftBrace => try self.parsegroup(),
            .LeftParen => try self.parsesubshell(),
            .TestOpen => try self.parsetest(), // `[[ .. ]] 2>/dev/null`
            .ArithCommand => try self.parsearithcommand(), // `(( .. )) 2>x`
            else => return null,
        };
        return try self.parseredirects(compound);
    }

    fn parsecommand(self: *Self) parsererror!*const ast.AstNode {
        // recursion depth check
        if (self.recursion_depth >= types.MAX_RECURSION_DEPTH) {
            return error.RecursionLimitExceeded;
        }

        self.recursion_depth = try types.checkedAdd(types.RecursionDepth, self.recursion_depth, 1);
        defer self.recursion_depth -= 1;

        // Compound commands accept trailing redirects that apply to the whole
        // construct — `while read x; do ...; done < file`, `{ ...; } > out`,
        // `for i in ..; do ..; done 2>err`.
        if (try self.parsecompound()) |compound| {
            return compound;
        }

        // A function definition's redirects bind at CALL time, not
        // definition time, so it must NOT be wrapped here — it keeps its own
        // exit and handles redirects on the stored body (via parsecompound).
        if (self.current_token.ty == .Function) {
            return self.parsefunction();
        }

        return self.parsesimplecommand();
    }

    // A leading word is a variable assignment only when the name left of '=' is a
    // valid identifier ([A-Za-z_][A-Za-z0-9_]*), optionally with a '+' (append) or
    // an array subscript name[..]. Otherwise it's an ordinary command word — e.g.
    // `a-b=c cmd` runs the command `a-b=c`, it is not an assignment.
    fn isAssignmentWord(text: []const u8) bool {
        const eq = std.mem.indexOfScalar(u8, text, '=') orelse return false;
        if (eq == 0) return false;
        // strip a trailing '+' (the += append form)
        var name_end = eq;
        if (text[eq - 1] == '+') name_end -= 1;
        // an array-subscript assignment ends the identifier at '['
        var id_end = name_end;
        if (std.mem.indexOfScalar(u8, text[0..name_end], '[')) |br| id_end = br;
        if (id_end == 0) return false;
        if (!(std.ascii.isAlphabetic(text[0]) or text[0] == '_')) return false;
        for (text[1..id_end]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
        }
        return true;
    }

    fn parsesimplecommand(self: *Self) parsererror!*const ast.AstNode {
        var words = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 32);

        // collect leading assignments (VAR=value prefix syntax)
        var prefix_assignments = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 4);

        // POSIX interleaves redirections with the rest of a simple command:
        // cmd_prefix is (assignment | redirect)*, cmd_suffix is (word | redirect)*.
        // `echo a 2>/dev/null b=c` has words after a redirect, and
        // `x=1 >f y=2` keeps both assignments. Collect them here, in source
        // order, and wrap the finished command in that same order below.
        var redirects = try std.ArrayList(RedirectSpec).initCapacity(self.builder.arena.allocator(), 2);

        while (self.current_token.ty != .Eof) {
            if (try self.parseredirectspec()) |r| {
                try redirects.append(self.builder.arena.allocator(), r);
                continue;
            }
            switch (self.current_token.ty) {
                .Word => {
                    // Check for POSIX function definition: name() compound_command.
                    // In POSIX/bash, an unquoted '(' after a command word is only valid
                    // as a function definition (array assignments `name=(...)` are lexed
                    // as a single Word token); anything else (e.g. `echo(hi)`,
                    // `echo() echo hi`) is a syntax error — never swallow '(' or ')'.
                    if (words.items.len == 0 and prefix_assignments.items.len == 0 and redirects.items.len == 0 and self.peek_token.ty == .LeftParen and !isAssignmentWord(self.current_token.value)) {
                        const name_line = self.current_token.line;
                        const name_col = self.current_token.column;
                        const name = try self.builder.arena.allocator().dupe(u8, self.current_token.value);
                        try self.nextToken(); // consume name
                        try self.nextToken(); // consume '('
                        if (self.current_token.ty != .RightParen) {
                            return error.UnexpectedToken;
                        }
                        try self.nextToken(); // consume ')'
                        while (self.current_token.ty == .NewLine) {
                            try self.nextToken();
                        }
                        const body = (try self.parsecompound()) orelse return error.UnexpectedToken;
                        return self.builder.createfunctiondef(name, body, name_line, name_col);
                    }

                    // Check if this word is an assignment (contains =)
                    // Only treat as assignment if no command words yet
                    if (words.items.len == 0 and isAssignmentWord(self.current_token.value)) {
                        const eq_pos = std.mem.indexOfScalar(u8, self.current_token.value, '=').?;
                        const token = self.current_token;

                        const name = token.value[0..eq_pos];
                        const value = token.value[eq_pos + 1 ..];

                        const assignment = try self.builder.createassignment(name, value, token.line, token.column);
                        try self.nextToken();

                        // collect as prefix — don't return yet, there may be a command following
                        try prefix_assignments.append(self.builder.arena.allocator(), assignment);
                        continue;
                    } else {
                        // Regular word (or assignment as argument to a command)
                        const word = try self.parseword();
                        try words.append(self.builder.arena.allocator(), word);
                    }
                },
                .String, .DoubleQuotedString => {
                    // Check if this quoted token is an assignment (VAR="value")
                    // Only treat as assignment if no command words yet
                    if (words.items.len == 0 and isAssignmentWord(self.current_token.value)) {
                        const eq_pos = std.mem.indexOfScalar(u8, self.current_token.value, '=').?;
                        const token = self.current_token;

                        const name = token.value[0..eq_pos];
                        const value = token.value[eq_pos + 1 ..];

                        const assignment = try self.builder.createassignment(name, value, token.line, token.column);
                        try self.nextToken();

                        // collect as prefix
                        try prefix_assignments.append(self.builder.arena.allocator(), assignment);
                        continue;
                    } else {
                        const word = try self.parseword();
                        try words.append(self.builder.arena.allocator(), word);
                    }
                },
                // process substitution <(cmd) or >(cmd)
                .ProcessSubstIn, .ProcessSubstOut => {
                    const token = self.current_token;
                    // store with marker prefix so eval can identify it
                    const prefix: []const u8 = if (token.ty == .ProcessSubstIn) "<(" else ">(";
                    const marked = try std.fmt.allocPrint(self.builder.arena.allocator(), "{s}{s})", .{ prefix, token.value });
                    const word = try self.builder.createword(marked, token.line, token.column);
                    try words.append(self.builder.arena.allocator(), word);
                    try self.nextToken();
                },
                // reserved words can be used as arguments (e.g., "echo done", "echo {", "echo }")
                .Done, .Fi, .Else, .Elif, .Then, .Do, .In, .For, .Select, .While, .Until, .If, .Case, .Esac, .Function, .LeftBrace, .RightBrace => {
                    if (words.items.len > 0) {
                        // treat keyword as word when it's an argument
                        const token = self.current_token;
                        const word = try self.builder.createword(token.value, token.line, token.column);
                        try words.append(self.builder.arena.allocator(), word);
                        try self.nextToken();
                    } else {
                        break; // keyword at start of command - not a simple command
                    }
                },
                else => break,
            }
        }

        const cmd = try self.buildsimplecommand(words.items, prefix_assignments.items, redirects.items);
        var wrapped = cmd;
        for (redirects.items) |r| wrapped = try self.wrapredirect(wrapped, r);
        return wrapped;
    }

    fn buildsimplecommand(
        self: *Self,
        words: []const *const ast.AstNode,
        prefix_assignments: []const *const ast.AstNode,
        redirects: []const RedirectSpec,
    ) parsererror!*const ast.AstNode {
        // bare assignments with no command following — return as-is
        if (words.len == 0 and prefix_assignments.len > 0) {
            if (prefix_assignments.len == 1) {
                return prefix_assignments[0];
            }
            return self.builder.createlist(
                prefix_assignments,
                prefix_assignments[0].line,
                prefix_assignments[0].column,
            );
        }

        if (words.len == 0) {
            // A command of only redirections (`>file`, `2>/dev/null`) opens,
            // creates or truncates its targets and succeeds, as in POSIX. Run
            // it as the no-op `:` so the redirect nodes still apply.
            if (redirects.len == 0) return error.EmptyCommand;
            const noop = try self.builder.createword(":", redirects[0].line, redirects[0].column);
            return self.builder.createcommand(&.{noop}, noop.line, noop.column);
        }

        // if we have prefix assignments, build combined children:
        // [assign1, assign2, ..., word0, word1, ...]
        // and store assignment count in value field
        if (prefix_assignments.len > 0) {
            const allocator = self.builder.arena.allocator();
            const n_prefix = prefix_assignments.len;
            const total = n_prefix + words.len;

            var children = try allocator.alloc(*const ast.AstNode, total);
            @memcpy(children[0..n_prefix], prefix_assignments);
            @memcpy(children[n_prefix..total], words);

            // encode prefix count as value string
            var count_buf: [16]u8 = undefined;
            const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{n_prefix}) catch "0";

            return self.builder.createnode(
                .command,
                count_str,
                children,
                children[n_prefix].line,
                children[n_prefix].column,
            );
        }

        return self.builder.createcommand(words, words[0].line, words[0].column);
    }

    const RedirectSpec = struct {
        op: []const u8,
        target: *const ast.AstNode,
        line: u32,
        column: u32,
    };

    /// Parse one redirection (operator + target) at the current token, or
    /// return null when the current token is not a redirection operator.
    fn parseredirectspec(self: *Self) parsererror!?RedirectSpec {
        const redirect_type = switch (self.current_token.ty) {
            .RedirectOutput => ">",
            .RedirectAppend => ">>",
            .RedirectInput => "<",
            .RedirectStderr => "2>",
            .RedirectStderrAppend => "2>>",
            .RedirectBoth => "2>&1",
            .RedirectToStderr => ">&2",
            .RedirectAll => "&>",
            .RedirectAllAppend => "&>>",
            .RedirectHereDoc => "<<<",
            .RedirectHereDocLiteral => "<<",
            // generic fd redirect (n>, n>>, n>&, n<, n<&, >|, >&): the exact
            // operator is carried in the token value; dupe it into the arena.
            .RedirectFd => try self.builder.arena.allocator().dupe(u8, self.current_token.value),
            else => return null,
        };

        const line = self.current_token.line;
        const column = self.current_token.column;
        try self.nextToken(); // consume redirect token

        // fd duplications don't need a target; a dummy word keeps the node shape
        const target = if (std.mem.eql(u8, redirect_type, "2>&1") or std.mem.eql(u8, redirect_type, ">&2"))
            try self.builder.createword("", line, column)
        else
            try self.parseword(); // filename or fd

        return .{ .op = redirect_type, .target = target, .line = line, .column = column };
    }

    fn wrapredirect(self: *Self, cmd: *const ast.AstNode, r: RedirectSpec) parsererror!*const ast.AstNode {
        return self.builder.createredirect(cmd, r.op, r.target, r.line, r.column);
    }

    fn parseredirects(self: *Self, base_cmd: *const ast.AstNode) parsererror!*const ast.AstNode {
        var cmd = base_cmd;
        while (try self.parseredirectspec()) |r| cmd = try self.wrapredirect(cmd, r);
        return cmd;
    }

    fn parseword(self: *Self) parsererror!*const ast.AstNode {
        if (self.state != .hasboth) return error.InvalidParserState;

        const token = self.current_token;

        // create node BEFORE nextToken to avoid buffer overwrite
        // (nextToken may reuse the buffer that token.value points to)
        const node = switch (token.ty) {
            .Word => try self.builder.createword(token.value, token.line, token.column),
            .DoubleQuotedString => try self.builder.createdoublequoted(token.value, token.line, token.column),
            .String => try self.builder.createstring(token.value, token.line, token.column),
            .ProcessSubstIn => blk: {
                const marked = try std.fmt.allocPrint(self.builder.arena.allocator(), "<({s})", .{token.value});
                break :blk try self.builder.createword(marked, token.line, token.column);
            },
            .ProcessSubstOut => blk: {
                const marked = try std.fmt.allocPrint(self.builder.arena.allocator(), ">({s})", .{token.value});
                break :blk try self.builder.createword(marked, token.line, token.column);
            },
            else => return error.UnexpectedToken,
        };

        try self.nextToken();
        return node;
    }

    // control structure parsing with bounds checking
    // Parse a condition (for if/while/until) as a full and-or list, allowing
    // pipelines, && / ||, [[ ]], and `!` negation. Consumes ; / newline
    // separators and stops at the terminator keyword (then / do).
    fn parseconditionlist(self: *Self, terminator: lexer.TokenType) parsererror!*const ast.AstNode {
        var commands = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 8);

        while (true) {
            // skip blank lines (leading or consecutive ';' is a syntax error)
            while (self.current_token.ty == .NewLine) {
                try self.nextToken();
            }
            if (self.current_token.ty == terminator or self.current_token.ty == .Eof) break;

            const cmd = try self.parseandor();
            try commands.append(self.builder.arena.allocator(), cmd);

            // require a separator unless the terminator follows directly
            if (self.current_token.ty == .Semicolon or self.current_token.ty == .NewLine) {
                try self.nextToken();
            } else if (self.current_token.ty != terminator) {
                return error.UnexpectedToken;
            }
        }

        if (commands.items.len == 0) return error.EmptyCommand;
        if (commands.items.len == 1) return commands.items[0];
        return self.builder.createlist(
            commands.items,
            commands.items[0].line,
            commands.items[0].column,
        );
    }

    fn parseif(self: *Self) parsererror!*const ast.AstNode {
        const if_token = self.current_token;
        try self.nextToken(); // consume 'if'

        // parse condition (full and-or list up to 'then')
        const condition = try self.parseconditionlist(.Then);

        // expect 'then'
        if (self.current_token.ty != .Then) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'then'

        // parse then branch
        const then_branch = try self.parsecommandlist();

        var else_branch: ?*const ast.AstNode = null;

        // handle elif/else clause
        if (self.current_token.ty == .Elif) {
            // elif is like a nested if in the else branch
            else_branch = try self.parseif();
        } else if (self.current_token.ty == .Else) {
            try self.nextToken(); // consume 'else'
            else_branch = try self.parsecommandlist();

            // expect 'fi' after else
            if (self.current_token.ty != .Fi) {
                return error.UnexpectedToken;
            }
            try self.nextToken(); // consume 'fi'
        } else {
            // no else/elif, expect 'fi'
            if (self.current_token.ty != .Fi) {
                return error.UnexpectedToken;
            }
            try self.nextToken(); // consume 'fi'
        }

        return self.builder.createif(
            condition,
            then_branch,
            else_branch,
            if_token.line,
            if_token.column,
        );
    }

    fn parsewhile(self: *Self) parsererror!*const ast.AstNode {
        const while_token = self.current_token;
        try self.nextToken(); // consume 'while'

        const condition = try self.parseconditionlist(.Do);

        if (self.current_token.ty != .Do) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'do'

        const body = try self.parsecommandlist();

        if (self.current_token.ty != .Done) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'done'

        return self.builder.createwhile(
            condition,
            body,
            while_token.line,
            while_token.column,
        );
    }

    fn parseuntil(self: *Self) parsererror!*const ast.AstNode {
        const until_token = self.current_token;
        try self.nextToken(); // consume 'until'

        const condition = try self.parseconditionlist(.Do);

        if (self.current_token.ty != .Do) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'do'

        const body = try self.parsecommandlist();

        if (self.current_token.ty != .Done) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'done'

        return self.builder.createuntil(
            condition,
            body,
            until_token.line,
            until_token.column,
        );
    }

    // (( expr )) as a standalone command — evaluate the arithmetic expression;
    // exit status is 0 if the result is non-zero, 1 otherwise (bash semantics).
    fn parsearithcommand(self: *Self) parsererror!*const ast.AstNode {
        const tok = self.current_token;
        // The token value points at the lexer's transient buffer; dupe now.
        const expr = try self.builder.arena.allocator().dupe(u8, tok.value);
        try self.nextToken(); // consume the (( )) token
        return self.builder.createarithcommand(expr, tok.line, tok.column);
    }

    fn parsefor(self: *Self) parsererror!*const ast.AstNode {
        const for_token = self.current_token;
        try self.nextToken(); // consume 'for'

        // C-style: for ((init; cond; update)); do ... done
        if (self.current_token.ty == .ArithCommand) {
            // Dupe the header now — the lexer buffer is reused by later tokens.
            const header = try self.builder.arena.allocator().dupe(u8, self.current_token.value);
            try self.nextToken(); // consume the (( )) header
            if (self.current_token.ty == .Semicolon) {
                try self.nextToken();
            }
            while (self.current_token.ty == .NewLine) {
                try self.nextToken();
            }
            if (self.current_token.ty != .Do) return error.UnexpectedToken;
            try self.nextToken(); // consume 'do'
            const body = try self.parsecommandlist();
            if (self.current_token.ty != .Done) return error.UnexpectedToken;
            try self.nextToken(); // consume 'done'
            return self.builder.createcfor(header, body, for_token.line, for_token.column);
        }

        // parse variable name
        const variable = try self.parseword();

        var values = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 32);

        // `for x; do ...` / `for x do ...` (no `in`) iterates over "$@"
        if (self.current_token.ty != .In) {
            if (self.current_token.ty == .Semicolon or self.current_token.ty == .NewLine or self.current_token.ty == .Do) {
                // `for x` with no list iterates over "$@" — a QUOTED expansion,
                // so each positional is one field and no re-splitting occurs. A
                // plain word node holding the literal `"$@"` would expand
                // unquoted and leak the quote characters into the fields (matches
                // parseselect's createdoublequoted form).
                const at = try self.builder.createdoublequoted("$@", for_token.line, for_token.column);
                try values.append(self.builder.arena.allocator(), at);
                // skip optional separator, then expect 'do'
                if (self.current_token.ty == .Semicolon) {
                    try self.nextToken();
                }
                while (self.current_token.ty == .NewLine) {
                    try self.nextToken();
                }
                if (self.current_token.ty != .Do) {
                    return error.UnexpectedToken;
                }
                try self.nextToken(); // consume 'do'
                const body = try self.parsecommandlist();
                if (self.current_token.ty != .Done) {
                    return error.UnexpectedToken;
                }
                try self.nextToken(); // consume 'done'
                return self.builder.createfor(variable, values.items, body, for_token.line, for_token.column);
            }
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'in'

        // parse value list
        while (self.current_token.ty != .Semicolon and
            self.current_token.ty != .NewLine and
            self.current_token.ty != .Do and
            self.current_token.ty != .Eof)
        {
            if (values.items.len >= self.source_len) {
                return error.TooManyArguments;
            }

            const value = try self.parseword();
            try values.append(self.builder.arena.allocator(), value);
        }

        // skip optional separator
        if (self.current_token.ty == .Semicolon) {
            try self.nextToken();
        }
        while (self.current_token.ty == .NewLine) {
            try self.nextToken();
        }

        if (self.current_token.ty != .Do) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'do'

        const body = try self.parsecommandlist();

        if (self.current_token.ty != .Done) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'done'

        return self.builder.createfor(
            variable,
            values.items,
            body,
            for_token.line,
            for_token.column,
        );
    }

    fn parseselect(self: *Self) parsererror!*const ast.AstNode {
        const select_token = self.current_token;
        try self.nextToken(); // consume 'select'

        // parse variable name
        const variable = try self.parseword();

        var values = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 32);

        // `select x; do ...` / `select x do ...` (no `in`) iterates over "$@"
        if (self.current_token.ty != .In) {
            if (self.current_token.ty == .Semicolon or self.current_token.ty == .NewLine or self.current_token.ty == .Do) {
                const at = try self.builder.createdoublequoted("$@", select_token.line, select_token.column);
                try values.append(self.builder.arena.allocator(), at);
                if (self.current_token.ty == .Semicolon) {
                    try self.nextToken();
                }
                while (self.current_token.ty == .NewLine) {
                    try self.nextToken();
                }
                if (self.current_token.ty != .Do) return error.UnexpectedToken;
                try self.nextToken(); // consume 'do'
                const body = try self.parsecommandlist();
                if (self.current_token.ty != .Done) return error.UnexpectedToken;
                try self.nextToken(); // consume 'done'
                return self.builder.createselect(variable, values.items, body, select_token.line, select_token.column);
            }
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'in'

        // parse value list
        while (self.current_token.ty != .Semicolon and
            self.current_token.ty != .NewLine and
            self.current_token.ty != .Do and
            self.current_token.ty != .Eof)
        {
            if (values.items.len >= self.source_len) {
                return error.TooManyArguments;
            }
            const value = try self.parseword();
            try values.append(self.builder.arena.allocator(), value);
        }

        // skip optional separator
        if (self.current_token.ty == .Semicolon) {
            try self.nextToken();
        }
        while (self.current_token.ty == .NewLine) {
            try self.nextToken();
        }

        if (self.current_token.ty != .Do) return error.UnexpectedToken;
        try self.nextToken(); // consume 'do'

        const body = try self.parsecommandlist();

        if (self.current_token.ty != .Done) return error.UnexpectedToken;
        try self.nextToken(); // consume 'done'

        return self.builder.createselect(variable, values.items, body, select_token.line, select_token.column);
    }

    fn parsecase(self: *Self) parsererror!*const ast.AstNode {
        const case_token = self.current_token;
        try self.nextToken(); // consume 'case'

        const expr = try self.parseword();

        if (self.current_token.ty != .In) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'in'

        // skip newlines after 'in'
        while (self.current_token.ty == .NewLine) {
            try self.nextToken();
        }

        // collect case items: [expr, item1, item2, ...]
        var children = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 32);
        try children.append(self.builder.arena.allocator(), expr);

        // parse case items until esac
        while (self.current_token.ty != .Esac and self.current_token.ty != .Eof) {
            // skip newlines between items
            while (self.current_token.ty == .NewLine) {
                try self.nextToken();
            }

            if (self.current_token.ty == .Esac) break;

            // parse case item
            const item = try self.parsecaseitem();
            try children.append(self.builder.arena.allocator(), item);
        }

        if (self.current_token.ty != .Esac) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume 'esac'

        return self.builder.createnode(
            .case_statement,
            "",
            children.items,
            case_token.line,
            case_token.column,
        );
    }

    /// A case arm's body may be empty. `a) ;;` is a legal no-op arm in bash and
    /// dash (verified against both), while an empty body in every other
    /// construct — function, group, subshell, `if`, loops — is a syntax error
    /// there too, so the case arm is the only place that needs this. An empty
    /// `.list` evaluates to status 0, which is what a no-op arm does.
    fn parsecasebody(self: *Self) parsererror!*const ast.AstNode {
        while (self.current_token.ty == .NewLine) {
            try self.nextToken();
        }
        if (self.current_token.ty == .DoubleSemi or self.current_token.ty == .Esac) {
            const tok = self.current_token;
            return self.builder.createnode(.list, "", &[_]*const ast.AstNode{}, tok.line, tok.column);
        }
        return self.parsecommandlist();
    }

    fn parsecaseitem(self: *Self) parsererror!*const ast.AstNode {
        const item_token = self.current_token;
        const allocator = self.builder.arena.allocator();

        // optional leading '('
        if (self.current_token.ty == .LeftParen) {
            try self.nextToken();
        }

        // parse alternation branches separated by '|'. Each branch keeps its own
        // node (rather than being concatenated into one '|'-joined string) so a
        // literal '|' inside a quoted/word token is never confused with the
        // Pipe token that separates real alternatives.
        var branches = try std.ArrayList(*const ast.AstNode).initCapacity(allocator, 4);

        // first pattern
        if (self.current_token.ty != .Word and self.current_token.ty != .String and
            self.current_token.ty != .DoubleQuotedString and self.current_token.ty != .ParameterExpansion)
        {
            return error.UnexpectedToken;
        }
        {
            const tok = self.current_token;
            try branches.append(allocator, try self.patternNode(tok));
        }
        try self.nextToken();

        // additional patterns separated by '|'
        while (self.current_token.ty == .Pipe) {
            try self.nextToken(); // consume '|'
            if (self.current_token.ty != .Word and self.current_token.ty != .String and
                self.current_token.ty != .DoubleQuotedString and self.current_token.ty != .ParameterExpansion)
            {
                return error.UnexpectedToken;
            }
            const tok = self.current_token;
            try branches.append(allocator, try self.patternNode(tok));
            try self.nextToken();
        }

        // expect ')' after pattern
        if (self.current_token.ty != .RightParen) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume ')'

        // parse body (command list until ';;' or 'esac'); may be empty
        const body = try self.parsecasebody();

        // expect ';;' to terminate case item (optional before esac)
        if (self.current_token.ty == .DoubleSemi) {
            try self.nextToken(); // consume ';;'
        } else if (self.current_token.ty != .Esac) {
            return error.UnexpectedToken;
        }

        // children[0] = body, children[1..] = one node per alternation branch
        // (each branch keeps its own node so a literal '|' inside a quoted/word
        // token is never confused with the Pipe token that separates real
        // alternatives — see evaluateCase in eval.zig)
        var children = try std.ArrayList(*const ast.AstNode).initCapacity(allocator, branches.items.len + 1);
        try children.append(allocator, body);
        try children.appendSlice(allocator, branches.items);

        return self.builder.createnode(
            .case_item,
            "",
            children.items,
            item_token.line,
            item_token.column,
        );
    }

    fn parsegroup(self: *Self) parsererror!*const ast.AstNode {
        const brace_token = self.current_token;
        try self.nextToken(); // consume '{'

        const body = try self.parsecommandlist();

        if (self.current_token.ty != .RightBrace) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume '}'

        return self.builder.createnode(
            .list,
            "",
            &[_]*const ast.AstNode{body},
            brace_token.line,
            brace_token.column,
        );
    }

    fn parsesubshell(self: *Self) parsererror!*const ast.AstNode {
        const paren_token = self.current_token;
        try self.nextToken(); // consume '('

        const body = try self.parsecommandlist();

        if (self.current_token.ty != .RightParen) {
            return error.UnexpectedToken;
        }
        try self.nextToken(); // consume ')'

        return self.builder.createnode(
            .subshell,
            "",
            &[_]*const ast.AstNode{body},
            paren_token.line,
            paren_token.column,
        );
    }

    fn parsefunction(self: *Self) parsererror!*const ast.AstNode {
        const func_token = self.current_token;
        try self.nextToken(); // consume 'function'

        // expect function name
        if (self.current_token.ty != .Word) {
            return error.UnexpectedToken;
        }
        const name = try self.builder.arena.allocator().dupe(u8, self.current_token.value);
        try self.nextToken();

        // optional ()
        if (self.current_token.ty == .LeftParen) {
            try self.nextToken(); // consume '('
            if (self.current_token.ty != .RightParen) {
                return error.UnexpectedToken;
            }
            try self.nextToken(); // consume ')'
        }

        while (self.current_token.ty == .NewLine) {
            try self.nextToken();
        }

        const body = (try self.parsecompound()) orelse return error.UnexpectedToken;

        return self.builder.createfunctiondef(name, body, func_token.line, func_token.column);
    }

    fn parsetest(self: *Self) parsererror!*const ast.AstNode {
        try self.nextToken(); // consume '[['

        // skip leading newlines
        while (self.current_token.ty == .NewLine) try self.nextToken();

        if (self.current_token.ty == .TestClose) {
            return error.UnexpectedToken; // empty [[ ]]
        }

        const expr = try self.parsetestOr();

        // skip trailing newlines
        while (self.current_token.ty == .NewLine) try self.nextToken();

        if (self.current_token.ty != .TestClose) {
            return error.UnexpectedToken; // expected ]]
        }
        try self.nextToken(); // consume ']]'

        return expr;
    }

    // or_expr := and_expr ( '||' and_expr )*
    fn parsetestOr(self: *Self) parsererror!*const ast.AstNode {
        var left = try self.parsetestAnd();
        while (self.current_token.ty == .Or) {
            const tok = self.current_token;
            try self.nextToken(); // consume '||'
            while (self.current_token.ty == .NewLine) try self.nextToken();
            const right = try self.parsetestAnd();
            left = try self.builder.createlogicalor(left, right, tok.line, tok.column);
        }
        return left;
    }

    // and_expr := unary ( '&&' unary )*
    fn parsetestAnd(self: *Self) parsererror!*const ast.AstNode {
        var left = try self.parsetestUnary();
        while (self.current_token.ty == .And) {
            const tok = self.current_token;
            try self.nextToken(); // consume '&&'
            while (self.current_token.ty == .NewLine) try self.nextToken();
            const right = try self.parsetestUnary();
            left = try self.builder.createlogicaland(left, right, tok.line, tok.column);
        }
        return left;
    }

    // unary := '!' unary | '(' or_expr ')' | primary
    // Note: a leading `!` is lexed as a plain Word token here.
    fn parsetestUnary(self: *Self) parsererror!*const ast.AstNode {
        while (self.current_token.ty == .NewLine) try self.nextToken();

        // negation: `!` as a standalone word negates the following sub-expression
        if (self.current_token.ty == .Word and std.mem.eql(u8, self.current_token.value, "!")) {
            const tok = self.current_token;
            try self.nextToken(); // consume '!'
            const sub = try self.parsetestUnary();
            const children = [_]*const ast.AstNode{sub};
            return self.builder.createnode(.test_expression, "!", &children, tok.line, tok.column);
        }

        // parenthesized grouping
        if (self.current_token.ty == .LeftParen) {
            try self.nextToken(); // consume '('
            while (self.current_token.ty == .NewLine) try self.nextToken();
            const inner = try self.parsetestOr();
            while (self.current_token.ty == .NewLine) try self.nextToken();
            if (self.current_token.ty != .RightParen) return error.UnexpectedToken;
            try self.nextToken(); // consume ')'
            return inner;
        }

        return self.parsetestPrimary();
    }

    // primary := operand+ where operands are words/strings/expansions.
    // `<` and `>` inside [[ ]] are string-comparison operators, not redirections,
    // so they are folded into the primary as operator words.
    fn parsetestPrimary(self: *Self) parsererror!*const ast.AstNode {
        const start = self.current_token;
        var words = try std.ArrayList(*const ast.AstNode).initCapacity(self.builder.arena.allocator(), 4);

        loop: while (true) {
            switch (self.current_token.ty) {
                .Word, .String, .DoubleQuotedString, .ParameterExpansion, .CommandSubstitution, .ProcessSubstIn, .ProcessSubstOut => {
                    const word = try self.parseword();
                    try words.append(self.builder.arena.allocator(), word);
                },
                .RedirectInput => {
                    const tok = self.current_token;
                    const node = try self.builder.createword("<", tok.line, tok.column);
                    try words.append(self.builder.arena.allocator(), node);
                    try self.nextToken();
                },
                .RedirectOutput => {
                    const tok = self.current_token;
                    const node = try self.builder.createword(">", tok.line, tok.column);
                    try words.append(self.builder.arena.allocator(), node);
                    try self.nextToken();
                },
                else => break :loop,
            }
        }

        if (words.items.len == 0) return error.UnexpectedToken;

        return self.builder.createnode(
            .test_expression,
            "",
            words.items,
            start.line,
            start.column,
        );
    }
};

// Parser size is acceptable for this use case
// Contains lexer state, arena allocator, and recursion tracking