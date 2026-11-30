const std = @import("std");
const bytes = @import("bytes.zig");

const LexemeByte = bytes.LexemeByte;

pub const Position = struct {
    line: u32,
    column: u32,
};

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const TokenKind = enum {
    left_brace,
    right_brace,
    left_paren,
    right_paren,
    left_bracket,
    right_bracket,
    colon,
    comma,
    capture,
    fragment,
    symbol,
    string,
    number,
    equal,
    equal_equal,
    bang_equal,
    greater,
    greater_equal,
    less,
    less_equal,
    amp_amp,
    pipe_pipe,
    bang,
    eof,
};

pub const Token = struct {
    kind: TokenKind,
    lexeme: []const u8,
    range: Range,
};

pub const Diagnostic = struct {
    line: u32 = 1,
    column: u32 = 1,
};

pub const Error = error{
    InvalidCharacter,
    InvalidCapture,
    InvalidFragment,
    InvalidStringEscape,
    UnclosedString,
    InvalidOperator,
};

pub const Tokenizer = struct {
    source: []const u8,
    index: usize = 0,
    line: u32 = 1,
    column: u32 = 1,
    diag: *Diagnostic,

    pub fn init(source: []const u8, diag: *Diagnostic) Tokenizer {
        diag.* = .{};
        return .{ .source = source, .diag = diag };
    }

    pub fn next(self: *Tokenizer) Error!Token {
        self.skipWhitespace();

        const start = self.position();
        const start_index = self.index;
        if (self.index >= self.source.len) return self.token(.eof, start, start_index);

        const c = self.source[self.index];
        switch (c) {
            '{' => return self.advanceToken(.left_brace, start, start_index),
            '}' => return self.advanceToken(.right_brace, start, start_index),
            '(' => return self.advanceToken(.left_paren, start, start_index),
            ')' => return self.advanceToken(.right_paren, start, start_index),
            '[' => return self.advanceToken(.left_bracket, start, start_index),
            ']' => return self.advanceToken(.right_bracket, start, start_index),
            ':' => return self.advanceToken(.colon, start, start_index),
            ',' => return self.advanceToken(.comma, start, start_index),
            '"' => return self.string(start, start_index),
            '@' => return self.capture(start, start_index),
            '$' => return self.fragment(start, start_index),
            '=' => return self.optionalEquals(.equal, .equal_equal, start, start_index),
            '!' => return self.bang(start, start_index),
            '>' => return self.optionalEquals(.greater, .greater_equal, start, start_index),
            '<' => return self.optionalEquals(.less, .less_equal, start, start_index),
            '&' => return self.requiredPair(.ampersand, .amp_amp, start, start_index),
            '|' => return self.requiredPair(.pipe, .pipe_pipe, start, start_index),
            else => {},
        }

        if (std.ascii.isDigit(c)) return self.number(start, start_index);
        if (bytes.isSymbol(c)) return self.symbol(start, start_index);

        self.failAt(start);
        return error.InvalidCharacter;
    }

    fn advanceToken(self: *Tokenizer, kind: TokenKind, start: Position, start_index: usize) Token {
        self.advance();
        return self.token(kind, start, start_index);
    }

    fn requiredPair(self: *Tokenizer, expected: LexemeByte, kind: TokenKind, start: Position, start_index: usize) Error!Token {
        self.advance();
        if (!self.matchNext(expected)) {
            self.failAt(start);
            return error.InvalidOperator;
        }
        self.advance();
        return self.token(kind, start, start_index);
    }

    fn optionalEquals(self: *Tokenizer, single_kind: TokenKind, equals_kind: TokenKind, start: Position, start_index: usize) Token {
        self.advance();
        if (self.matchNext(.equal_sign)) {
            self.advance();
            return self.token(equals_kind, start, start_index);
        }
        return self.token(single_kind, start, start_index);
    }

    fn bang(self: *Tokenizer, start: Position, start_index: usize) Token {
        self.advance();
        if (self.matchNext(.equal_sign)) {
            self.advance();
            return self.token(.bang_equal, start, start_index);
        }
        return self.token(.bang, start, start_index);
    }

    fn capture(self: *Tokenizer, start: Position, start_index: usize) Error!Token {
        self.advance();
        if (self.index >= self.source.len or !bytes.isSymbol(self.source[self.index])) {
            self.failAt(start);
            return error.InvalidCapture;
        }
        self.consumeSymbolChars();
        return self.token(.capture, start, start_index);
    }

    fn fragment(self: *Tokenizer, start: Position, start_index: usize) Error!Token {
        self.advance();
        if (self.index >= self.source.len or !bytes.isSymbol(self.source[self.index])) {
            self.failAt(start);
            return error.InvalidFragment;
        }
        self.consumeSymbolChars();
        return self.token(.fragment, start, start_index);
    }

    fn symbol(self: *Tokenizer, start: Position, start_index: usize) Token {
        self.consumeSymbolChars();
        return self.token(.symbol, start, start_index);
    }

    fn number(self: *Tokenizer, start: Position, start_index: usize) Token {
        while (self.index < self.source.len and std.ascii.isDigit(self.source[self.index])) self.advance();
        return self.token(.number, start, start_index);
    }

    fn string(self: *Tokenizer, start: Position, start_index: usize) Error!Token {
        self.advance();
        while (self.index < self.source.len) {
            const c = self.source[self.index];
            if (bytes.isLexemeByte(c, .double_quote)) {
                self.advance();
                return self.token(.string, start, start_index);
            }
            if (bytes.isLineBreak(c)) {
                self.failAt(self.position());
                return error.UnclosedString;
            }
            if (bytes.isLexemeByte(c, .backslash)) {
                try self.escape();
                continue;
            }
            self.advance();
        }
        self.failAt(start);
        return error.UnclosedString;
    }

    fn escape(self: *Tokenizer) Error!void {
        self.advance();
        if (self.index >= self.source.len) {
            self.failAt(self.position());
            return error.UnclosedString;
        }
        if (!bytes.isValidEscape(self.source[self.index])) {
            self.failAt(self.position());
            return error.InvalidStringEscape;
        }
        self.advance();
    }

    fn consumeSymbolChars(self: *Tokenizer) void {
        while (self.index < self.source.len and bytes.isSymbol(self.source[self.index])) self.advance();
    }

    fn skipWhitespace(self: *Tokenizer) void {
        while (self.index < self.source.len) {
            if (!bytes.isWhitespace(self.source[self.index])) return;
            self.advance();
        }
    }

    fn advance(self: *Tokenizer) void {
        if (bytes.isLexemeByte(self.source[self.index], .line_feed)) {
            self.line += 1;
            self.column = 1;
        } else {
            self.column += 1;
        }
        self.index += 1;
    }

    fn token(self: Tokenizer, kind: TokenKind, start: Position, start_index: usize) Token {
        return .{
            .kind = kind,
            .lexeme = self.source[start_index..self.index],
            .range = .{ .start = start, .end = self.position() },
        };
    }

    fn position(self: Tokenizer) Position {
        return .{ .line = self.line, .column = self.column };
    }

    fn matchNext(self: Tokenizer, expected: LexemeByte) bool {
        if (self.index >= self.source.len) return false;
        return bytes.isLexemeByte(self.source[self.index], expected);
    }

    fn failAt(self: *Tokenizer, pos: Position) void {
        self.diag.* = .{ .line = pos.line, .column = pos.column };
    }
};

test "tokenizer: tokenizes a representative rule" {
    const collectKinds = @import("dsl-test").utils.collectKinds;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const source =
        \\rule no-console {
        \\  lang ts, tsx
        \\
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @receiver
        \\    }
        \\  }
        \\
        \\  where {
        \\    text(@receiver) == "console" && !capture(@ignored)
        \\  }
        \\
        \\  emit @match {
        \\    message "console is not allowed"
        \\  }
        \\}
        \\
    ;

    const kinds = try collectKinds(arena.allocator(), source);

    try std.testing.expectEqualSlices(TokenKind, &.{
        .symbol,      .symbol,      .left_brace,
        .symbol,      .symbol,      .comma,
        .symbol,      .symbol,      .symbol,
        .capture,     .left_brace,  .symbol,
        .colon,       .symbol,      .left_brace,
        .symbol,      .colon,       .symbol,
        .capture,     .right_brace, .right_brace,
        .symbol,      .left_brace,  .symbol,
        .left_paren,  .capture,     .right_paren,
        .equal_equal, .string,      .amp_amp,
        .bang,        .symbol,      .left_paren,
        .capture,     .right_paren, .right_brace,
        .symbol,      .capture,     .left_brace,
        .symbol,      .string,      .right_brace,
        .right_brace, .eof,
    }, kinds);
}

test "tokenizer: tracks one-based line and column ranges" {
    var diag: Diagnostic = .{};
    var t = Tokenizer.init("\n  match @node", &diag);

    const symbol = try t.next();

    try std.testing.expectEqual(TokenKind.symbol, symbol.kind);
    try std.testing.expectEqual(@as(u32, 2), symbol.range.start.line);
    try std.testing.expectEqual(@as(u32, 3), symbol.range.start.column);
    try std.testing.expectEqual(@as(u32, 2), symbol.range.end.line);
    try std.testing.expectEqual(@as(u32, 8), symbol.range.end.column);

    const capture = try t.next();

    try std.testing.expectEqual(TokenKind.capture, capture.kind);
    try std.testing.expectEqual(@as(u32, 2), capture.range.start.line);
    try std.testing.expectEqual(@as(u32, 9), capture.range.start.column);
    try std.testing.expectEqual(@as(u32, 2), capture.range.end.line);
    try std.testing.expectEqual(@as(u32, 14), capture.range.end.column);
}

test "tokenizer: recognizes all operators and delimiters" {
    const collectKinds = @import("dsl-test").utils.collectKinds;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const kinds = try collectKinds(arena.allocator(), "{}()[]:, == != > >= < <= && || !");
    try std.testing.expectEqualSlices(TokenKind, &.{
        .left_brace,
        .right_brace,
        .left_paren,
        .right_paren,
        .left_bracket,
        .right_bracket,
        .colon,
        .comma,
        .equal_equal,
        .bang_equal,
        .greater,
        .greater_equal,
        .less,
        .less_equal,
        .amp_amp,
        .pipe_pipe,
        .bang,
        .eof,
    }, kinds);
}

test "tokenizer: validates supported string escapes" {
    const expectToken = @import("dsl-test").matchers.expectToken;

    try expectToken("\"a\\\\b\\\"c\\nd\\re\\t\"", .string, "\"a\\\\b\\\"c\\nd\\re\\t\"");
}

test "tokenizer: tokenizes captures symbols strings and numbers" {
    const expectToken = @import("dsl-test").matchers.expectToken;

    try expectToken("@match", .capture, "@match");
    try expectToken("no-console", .symbol, "no-console");
    try expectToken("30000", .number, "30000");
    try expectToken("\"console\"", .string, "\"console\"");
}

test "tokenizer: tokenizes fragments and bare equals" {
    const expectToken = @import("dsl-test").matchers.expectToken;

    try expectToken("$callable", .fragment, "$callable");
    try expectToken("=", .equal, "=");
    try expectToken("==", .equal_equal, "==");
}

test "tokenizer: rejects invalid string escapes" {
    var diag: Diagnostic = .{};
    var t = Tokenizer.init("message \"bad\\x\"", &diag);

    _ = try t.next();

    try std.testing.expectError(error.InvalidStringEscape, t.next());
    try std.testing.expectEqual(@as(u32, 1), diag.line);
    try std.testing.expectEqual(@as(u32, 14), diag.column);
}

test "tokenizer: rejects unclosed strings" {
    var diag: Diagnostic = .{};
    var t = Tokenizer.init("message \"bad", &diag);

    _ = try t.next();

    try std.testing.expectError(error.UnclosedString, t.next());
    try std.testing.expectEqual(@as(u32, 1), diag.line);
    try std.testing.expectEqual(@as(u32, 9), diag.column);
}

test "tokenizer: rejects comments as invalid characters" {
    var diag: Diagnostic = .{};
    var t = Tokenizer.init("rule a # no comments", &diag);

    _ = try t.next();
    _ = try t.next();

    try std.testing.expectError(error.InvalidCharacter, t.next());
    try std.testing.expectEqual(@as(u32, 1), diag.line);
    try std.testing.expectEqual(@as(u32, 8), diag.column);
}

test "tokenizer: rejects incomplete captures and operators" {
    var diag_capture: Diagnostic = .{};
    var capture = Tokenizer.init("@", &diag_capture);
    try std.testing.expectError(error.InvalidCapture, capture.next());
    try std.testing.expectEqual(@as(u32, 1), diag_capture.column);

    var diag_fragment: Diagnostic = .{};
    var fragment = Tokenizer.init("$", &diag_fragment);

    try std.testing.expectError(error.InvalidFragment, fragment.next());
    try std.testing.expectEqual(@as(u32, 1), diag_fragment.column);

    var diag_amp: Diagnostic = .{};
    var amp = Tokenizer.init("&", &diag_amp);

    try std.testing.expectError(error.InvalidOperator, amp.next());
    try std.testing.expectEqual(@as(u32, 1), diag_amp.column);
}
