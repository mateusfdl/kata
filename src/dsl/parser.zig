const std = @import("std");
const ast = @import("ast.zig");
const bytes = @import("bytes.zig");
const tokenizer = @import("tokenizer.zig");

const Token = tokenizer.Token;
const TokenKind = tokenizer.TokenKind;

pub const Diagnostic = tokenizer.Diagnostic;

pub const Error = tokenizer.Error || error{
    OutOfMemory,
    InvalidNumber,
    ExpectedRule,
    ExpectedSymbol,
    ExpectedString,
    ExpectedCapture,
    ExpectedLeftBrace,
    ExpectedRightBrace,
    ExpectedLeftBracket,
    ExpectedRightBracket,
    EmptySetLiteral,
    ExpectedRightParen,
    ExpectedColon,
    ExpectedMessage,
    ExpectedEqual,
    InvalidNegatedField,
    UnknownFragment,
    DuplicateFragment,
    UnusedFragment,
    FragmentCaptureConflict,
    UnknownClause,
    DuplicateClause,
    EmptyWhere,
    MissingEmit,
    MissingMatch,
    MissingLanguage,
    InvalidRuleId,
    InvalidKind,
    InvalidSeverity,
    InvalidExpression,
    ExpectedComposition,
    ExpectedComparison,
    ExpectedWhere,
    NestedComposition,
    ExpectedSafety,
    DuplicateFix,
};

const Keyword = enum {
    rule,
    kind,
    local,
    project,
    lang,
    severity,
    @"error",
    warn,
    exclude,
    paths,
    match,
    where,
    emit,
    message,
    fix,
    suggest,
    safe,
    unsafe,
    inside,
    has,
    parent,
    follows,
    precedes,
    between,
    count,
    exists,
    not,
    in,
    any,
    all,
    pattern,
    until,
};

const Fragment = struct {
    pattern: ast.NodePattern,
    range: tokenizer.Range,
    used: bool,
};

const FieldBlock = struct {
    fields: []const ast.FieldPattern,
    absent_fields: []const []const u8,
    end: tokenizer.Position,
};

const ParsedNodeKind = struct {
    value: ast.NodeKind,
    range: tokenizer.Range,
};

const AnonymousNodeKind = enum {
    allowed,
    rejected,
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    tokenizer: tokenizer.Tokenizer,
    diag: *Diagnostic,
    current: Token,
    fragments: std.StringArrayHashMapUnmanaged(Fragment) = .empty,

    pub fn init(allocator: std.mem.Allocator, source: []const u8, diag: *Diagnostic) Error!Parser {
        var t = tokenizer.Tokenizer.init(source, diag);
        const current = try t.next();
        return .{
            .allocator = allocator,
            .tokenizer = t,
            .diag = diag,
            .current = current,
        };
    }

    pub fn parseFile(self: *Parser) Error!ast.File {
        if (self.current.kind == .eof) {
            self.failAt(self.current);
            return error.ExpectedRule;
        }

        var rules: std.ArrayList(ast.Rule) = .empty;

        while (self.current.kind != .eof) {
            if (self.currentIs(.pattern)) {
                try self.parseFragmentDeclaration();
                continue;
            }

            try rules.append(self.allocator, try self.parseRule());
        }

        if (rules.items.len == 0) {
            self.failAt(self.current);

            return error.ExpectedRule;
        }
        try self.rejectUnusedFragments();

        return .{ .rules = try rules.toOwnedSlice(self.allocator) };
    }

    fn parseFragmentDeclaration(self: *Parser) Error!void {
        try self.advance();
        const name = try self.expectSymbol(error.ExpectedSymbol);
        _ = try self.expect(.equal, error.ExpectedEqual);
        const pattern = try self.parseNodePattern(.allowed);
        const entry = try self.fragments.getOrPut(self.allocator, name.lexeme);
        if (entry.found_existing) {
            self.failAt(name);

            return error.DuplicateFragment;
        }

        entry.value_ptr.* = .{ .pattern = pattern, .range = name.range, .used = false };
    }

    fn rejectUnusedFragments(self: *Parser) Error!void {
        for (self.fragments.values()) |fragment| {
            if (fragment.used) continue;
            self.diag.* = .{
                .line = fragment.range.start.line,
                .column = fragment.range.start.column,
            };

            return error.UnusedFragment;
        }
    }

    fn parseRule(self: *Parser) Error!ast.Rule {
        const start = self.current;
        try self.expectKeyword(.rule, error.ExpectedRule);
        const id = try self.expectSymbol(error.ExpectedSymbol);
        if (!isRuleId(id.lexeme)) {
            self.failAt(id);

            return error.InvalidRuleId;
        }
        _ = try self.expect(.left_brace, error.ExpectedLeftBrace);

        var kind: ast.RuleKind = .local;
        var languages: []const []const u8 = &.{};
        var severity: ast.Severity = .@"error";
        var exclude_paths: []const []const u8 = &.{};
        var match_clause: ?ast.Match = null;
        var predicates: []const ast.Predicate = &.{};
        var emit: ?ast.Emit = null;
        var seen_kind = false;
        var seen_lang = false;
        var seen_severity = false;
        var seen_exclude = false;
        var seen_where = false;

        while (self.current.kind != .right_brace) {
            if (self.current.kind == .eof) {
                self.failAt(self.current);

                return error.ExpectedRightBrace;
            }
            const clause = try self.expectSymbol(error.UnknownClause);
            const keyword = keywordFromToken(clause) orelse {
                self.failAt(clause);

                return error.UnknownClause;
            };
            switch (keyword) {
                .kind => {
                    try self.rejectDuplicate(clause, &seen_kind);
                    kind = try self.parseKind();
                },
                .lang => {
                    try self.rejectDuplicate(clause, &seen_lang);
                    languages = try self.parseSymbolList();
                },
                .severity => {
                    try self.rejectDuplicate(clause, &seen_severity);
                    severity = try self.parseSeverity();
                },
                .exclude => {
                    try self.rejectDuplicate(clause, &seen_exclude);
                    try self.expectKeyword(.paths, error.ExpectedSymbol);

                    exclude_paths = try self.parseStringOrSymbolList();
                },
                .match => {
                    if (match_clause != null) {
                        self.failAt(clause);

                        return error.DuplicateClause;
                    }

                    match_clause = try self.parseMatch();
                },
                .where => {
                    try self.rejectDuplicate(clause, &seen_where);

                    predicates = try self.parseWhere();
                },
                .emit => {
                    if (emit != null) {
                        self.failAt(clause);

                        return error.DuplicateClause;
                    }

                    emit = try self.parseEmit(clause);
                },
                else => {
                    self.failAt(clause);

                    return error.UnknownClause;
                },
            }
        }

        const end = self.current;
        try self.advance();

        if (emit == null) {
            self.failAt(id);
            return error.MissingEmit;
        }
        if (kind == .local and languages.len == 0) {
            self.failAt(id);
            return error.MissingLanguage;
        }
        if (kind == .local and match_clause == null) {
            self.failAt(id);
            return error.MissingMatch;
        }

        return .{
            .id = id.lexeme,
            .kind = kind,
            .languages = languages,
            .severity = severity,
            .exclude_paths = exclude_paths,
            .match = match_clause,
            .where = predicates,
            .emit = emit.?,
            .range = .{ .start = start.range.start, .end = end.range.end },
        };
    }

    fn parseKind(self: *Parser) Error!ast.RuleKind {
        const value = try self.expectSymbol(error.ExpectedSymbol);
        if (isKeyword(value, .local)) return .local;
        if (isKeyword(value, .project)) return .project;

        self.failAt(value);
        return error.InvalidKind;
    }

    fn parseSeverity(self: *Parser) Error!ast.Severity {
        const value = try self.expectSymbol(error.ExpectedSymbol);
        if (isKeyword(value, .@"error")) return .@"error";
        if (isKeyword(value, .warn)) return .warn;

        self.failAt(value);
        return error.InvalidSeverity;
    }

    fn parseSymbolList(self: *Parser) Error![]const []const u8 {
        return self.parseList(parseSymbolLexeme);
    }

    fn parseStringOrSymbolList(self: *Parser) Error![]const []const u8 {
        return self.parseList(parseStringOrSymbol);
    }

    fn parseList(self: *Parser, comptime parseItem: fn (*Parser) Error![]const u8) Error![]const []const u8 {
        var items: std.ArrayList([]const u8) = .empty;
        try items.append(self.allocator, try parseItem(self));
        while (try self.consume(.comma)) {
            try items.append(self.allocator, try parseItem(self));
        }

        return items.toOwnedSlice(self.allocator);
    }

    fn parseSymbolLexeme(self: *Parser) Error![]const u8 {
        return (try self.expectSymbol(error.ExpectedSymbol)).lexeme;
    }

    fn parseStringOrSymbol(self: *Parser) Error![]const u8 {
        if (self.current.kind == .string) return self.parseString();

        return (try self.expectSymbol(error.ExpectedSymbol)).lexeme;
    }

    fn parseMatch(self: *Parser) Error!ast.Match {
        if (self.current.kind == .symbol and self.currentIs(.kind)) {
            const start = self.current;
            try self.advance();
            const kind = try self.expectSymbol(error.ExpectedSymbol);
            const capture = try self.parseOptionalCapture();

            return .{ .kind = .{
                .kind = kind.lexeme,
                .capture = capture,
                .range = .{ .start = start.range.start, .end = lastRangeEnd(capture, kind) },
            } };
        }

        return .{ .node = try self.parseNodePattern(.rejected) };
    }

    fn parseNodePattern(self: *Parser, anonymous: AnonymousNodeKind) Error!ast.NodePattern {
        if (self.current.kind == .fragment) return self.parseFragmentReference(anonymous);
        const node = try self.parseNodeKind(anonymous);
        const capture = try self.parseOptionalCapture();
        var fields: []const ast.FieldPattern = &.{};
        var absent_fields: []const []const u8 = &.{};
        var end = node.range.end;

        if (capture) |value| end = value.range.end;
        if (try self.consume(.left_brace)) {
            const block = try self.parseFieldBlock();
            fields = block.fields;

            absent_fields = block.absent_fields;
            end = block.end;
        }

        return .{
            .node_kind = node.value,
            .capture = capture,
            .fields = fields,
            .absent_fields = absent_fields,
            .range = .{ .start = node.range.start, .end = end },
        };
    }

    fn parseFieldBlock(self: *Parser) Error!FieldBlock {
        var list: std.ArrayList(ast.FieldPattern) = .empty;
        var absents: std.ArrayList([]const u8) = .empty;
        while (self.current.kind != .right_brace) {
            if (self.current.kind == .eof) {
                self.failAt(self.current);

                return error.ExpectedRightBrace;
            }

            if (self.current.kind == .bang) {
                try absents.append(self.allocator, try self.parseAbsentField());

                continue;
            }

            try list.append(self.allocator, try self.parseFieldPattern());
        }

        const end = self.current.range.end;
        try self.advance();

        return .{
            .fields = try list.toOwnedSlice(self.allocator),
            .absent_fields = try absents.toOwnedSlice(self.allocator),
            .end = end,
        };
    }

    fn parseFragmentReference(self: *Parser, anonymous: AnonymousNodeKind) Error!ast.NodePattern {
        const token = self.current;
        try self.advance();
        const entry = self.fragments.getPtr(token.lexeme[1..]) orelse {
            self.failAt(token);

            return error.UnknownFragment;
        };

        entry.used = true;
        const fragment = entry.pattern;
        if (anonymous == .rejected and hasAnonymousRoot(fragment)) {
            self.failAt(token);

            return error.ExpectedSymbol;
        }

        const capture = try self.parseOptionalCapture();
        if (capture != null and fragment.capture != null) {
            self.failAt(token);

            return error.FragmentCaptureConflict;
        }
        var fields = fragment.fields;
        var absent_fields = fragment.absent_fields;
        var end = token.range.end;
        if (capture) |value| end = value.range.end;
        if (try self.consume(.left_brace)) {
            const block = try self.parseFieldBlock();
            fields = try self.concatFields(fragment.fields, block.fields);
            absent_fields = try self.concatAbsent(fragment.absent_fields, block.absent_fields);
            end = block.end;
        }

        return .{
            .node_kind = fragment.node_kind,
            .capture = capture orelse fragment.capture,
            .fields = fields,
            .absent_fields = absent_fields,
            .range = .{ .start = token.range.start, .end = end },
        };
    }

    fn concatFields(
        self: *Parser,
        first: []const ast.FieldPattern,
        second: []const ast.FieldPattern,
    ) Error![]const ast.FieldPattern {
        if (first.len == 0) return second;
        const out = try self.allocator.alloc(ast.FieldPattern, first.len + second.len);
        @memcpy(out[0..first.len], first);
        @memcpy(out[first.len..], second);

        return out;
    }

    fn concatAbsent(
        self: *Parser,
        first: []const []const u8,
        second: []const []const u8,
    ) Error![]const []const u8 {
        if (first.len == 0) return second;
        const out = try self.allocator.alloc([]const u8, first.len + second.len);
        @memcpy(out[0..first.len], first);
        @memcpy(out[first.len..], second);

        return out;
    }

    fn parseAbsentField(self: *Parser) Error![]const u8 {
        _ = try self.expect(.bang, error.InvalidNegatedField);
        const name = try self.expectSymbol(error.ExpectedSymbol);
        if (patternRelation(name.lexeme) != .field) {
            self.failAt(name);

            return error.InvalidNegatedField;
        }

        return name.lexeme;
    }

    fn parseNodeKind(self: *Parser, anonymous: AnonymousNodeKind) Error!ParsedNodeKind {
        switch (self.current.kind) {
            .symbol => {
                const token = try self.expectSymbol(error.ExpectedSymbol);
                return .{ .value = .{ .symbol = token.lexeme }, .range = token.range };
            },
            .string => {
                if (anonymous == .rejected) {
                    self.failAt(self.current);
                    return error.ExpectedSymbol;
                }
                const token = try self.parseStringLiteral();

                return .{ .value = .{ .anonymous = token.value }, .range = token.range };
            },
            .left_bracket => return self.parseAlternation(anonymous),
            else => {
                self.failAt(self.current);

                return error.ExpectedSymbol;
            },
        }
    }

    fn parseAlternation(self: *Parser, anonymous: AnonymousNodeKind) Error!ParsedNodeKind {
        const start = try self.expect(.left_bracket, error.ExpectedSymbol);
        var branches: std.ArrayList(ast.NodePattern) = .empty;
        try branches.append(self.allocator, try self.parseNodePattern(anonymous));
        while (try self.consume(.comma)) {
            if (self.current.kind == .right_bracket) break;
            try branches.append(self.allocator, try self.parseNodePattern(anonymous));
        }

        const end = try self.expect(.right_bracket, error.ExpectedRightBracket);

        return .{
            .value = .{ .alternation = try branches.toOwnedSlice(self.allocator) },
            .range = .{ .start = start.range.start, .end = end.range.end },
        };
    }

    fn parseFieldPattern(self: *Parser) Error!ast.FieldPattern {
        const name = try self.expectSymbol(error.ExpectedSymbol);
        _ = try self.expect(.colon, error.ExpectedColon);
        const pattern = try self.parseNodePattern(.allowed);

        return .{
            .relation = patternRelation(name.lexeme),
            .pattern = pattern,
            .range = .{ .start = name.range.start, .end = pattern.range.end },
        };
    }

    fn parseWhere(self: *Parser) Error![]const ast.Predicate {
        const start = try self.expect(.left_brace, error.ExpectedLeftBrace);
        var predicates: std.ArrayList(ast.Predicate) = .empty;
        while (self.current.kind != .right_brace) {
            if (self.current.kind == .eof) {
                self.failAt(self.current);

                return error.ExpectedRightBrace;
            }

            try predicates.append(self.allocator, try self.parsePredicate());
        }

        try self.advance();
        if (predicates.items.len == 0) {
            self.failAt(start);

            return error.EmptyWhere;
        }

        return predicates.toOwnedSlice(self.allocator);
    }

    fn parsePredicate(self: *Parser) Error!ast.Predicate {
        if (try self.groupOp()) |op| return self.parseGroupPredicate(op);
        if (self.currentIs(.exists)) return self.parseFactExistsPredicate(false);
        if (self.currentIs(.not) and isKeyword(try self.peek(), .exists)) {
            try self.advance();

            return self.parseFactExistsPredicate(true);
        }
        if (self.currentIs(.count) and (try self.peek()).kind == .symbol) {
            return self.parseFactCountPredicate();
        }
        if (compositionKeyword(self.current)) |keyword| {
            return self.parseCompositionPredicate(keyword);
        }

        return .{ .expression = try self.parseExpression() };
    }

    fn groupOp(self: *Parser) Error!?ast.GroupOp {
        if (self.current.kind != .symbol) return null;
        const op: ast.GroupOp = if (isKeyword(self.current, .any))
            .any
        else if (isKeyword(self.current, .all))
            .all
        else
            return null;
        if ((try self.peek()).kind != .left_brace) return null;

        return op;
    }

    fn parseGroupPredicate(self: *Parser, op: ast.GroupOp) Error!ast.Predicate {
        try self.advance();
        const start = try self.expect(.left_brace, error.ExpectedLeftBrace);
        var predicates: std.ArrayList(ast.Predicate) = .empty;
        while (self.current.kind != .right_brace) {
            if (self.current.kind == .eof) {
                self.failAt(self.current);

                return error.ExpectedRightBrace;
            }

            try predicates.append(self.allocator, try self.parsePredicate());
        }

        try self.advance();
        if (predicates.items.len == 0) {
            self.failAt(start);

            return error.EmptyWhere;
        }

        return .{ .group = .{
            .op = op,
            .predicates = try predicates.toOwnedSlice(self.allocator),
        } };
    }

    fn parseFactExistsPredicate(self: *Parser, negated: bool) Error!ast.Predicate {
        try self.expectKeyword(.exists, error.ExpectedSymbol);

        return .{ .fact_exists = .{
            .query = try self.parseFactQuery(),
            .negated = negated,
        } };
    }

    fn parseFactCountPredicate(self: *Parser) Error!ast.Predicate {
        try self.expectKeyword(.count, error.ExpectedSymbol);
        const query = try self.parseFactQuery();
        const op = compareOp(self.current.kind) orelse {
            self.failAt(self.current);

            return error.ExpectedComparison;
        };

        try self.advance();
        const value = try self.parseNumberLiteral();

        return .{ .fact_count = .{ .query = query, .op = op, .value = value.value } };
    }

    fn parseFactQuery(self: *Parser) Error!ast.FactQuery {
        const fact = try self.expectSymbol(error.ExpectedSymbol);
        const capture = try self.expectCapture();
        var predicates: []const ast.Predicate = &.{};
        var end = capture.range.end;

        if (try self.consume(.left_brace)) {
            try self.expectKeyword(.where, error.ExpectedWhere);
            predicates = try self.parseWhere();
            end = (try self.expect(.right_brace, error.ExpectedRightBrace)).range.end;
        }

        return .{
            .fact = fact.lexeme,
            .capture = capture,
            .where = predicates,
            .range = .{ .start = fact.range.start, .end = end },
        };
    }

    fn parseCompositionPredicate(self: *Parser, keyword: Keyword) Error!ast.Predicate {
        try self.advance();
        if (keyword == .count) {
            const matcher = try self.parseNestedMatcher();
            const op = compareOp(self.current.kind) orelse {
                self.failAt(self.current);

                return error.ExpectedComparison;
            };

            try self.advance();
            const value = try self.parseNumberLiteral();

            return .{ .count = .{ .matcher = matcher, .op = op, .value = value.value } };
        }

        var negated = false;
        var op = keyword;
        if (op == .not) {
            negated = true;
            const inner = self.current;
            op = compositionKeyword(inner) orelse {
                self.failAt(inner);

                return error.ExpectedComposition;
            };

            if (compositionOp(op) == null) {
                self.failAt(inner);

                return error.ExpectedComposition;
            }

            try self.advance();
        }

        const subject = try self.expectCapture();
        const second = if (op == .between) try self.expectCapture() else null;
        const matcher = try self.parseNestedMatcherFor(subject);
        var until: []const []const u8 = &.{};
        if (op == .inside and self.currentIs(.until)) {
            try self.advance();

            until = try self.parseSymbolList();
        }

        return .{ .composition = .{
            .op = compositionOp(op).?,
            .negated = negated,
            .matcher = matcher,
            .second = second,
            .until = until,
        } };
    }

    fn parseNestedMatcher(self: *Parser) Error!ast.NestedMatcher {
        return self.parseNestedMatcherFor(try self.expectCapture());
    }

    fn parseNestedMatcherFor(self: *Parser, subject: ast.Capture) Error!ast.NestedMatcher {
        const node = try self.parseNodeKind(.rejected);
        const capture = try self.parseOptionalCapture();
        var fields: []const ast.FieldPattern = &.{};
        var absent_fields: []const []const u8 = &.{};
        var where: []const ast.Expression = &.{};
        var end = node.range.end;

        if (capture) |value| end = value.range.end;

        if (try self.consume(.left_brace)) {
            var list: std.ArrayList(ast.FieldPattern) = .empty;
            var absents: std.ArrayList([]const u8) = .empty;
            var seen_where = false;
            while (self.current.kind != .right_brace) {
                if (self.current.kind == .eof) {
                    self.failAt(self.current);

                    return error.ExpectedRightBrace;
                }
                if (self.current.kind == .bang) {
                    if (seen_where) {
                        self.failAt(self.current);

                        return error.ExpectedRightBrace;
                    }

                    try absents.append(self.allocator, try self.parseAbsentField());

                    continue;
                }

                const name = try self.expectSymbol(error.ExpectedSymbol);
                if (isKeyword(name, .where) and self.current.kind == .left_brace) {
                    try self.rejectDuplicate(name, &seen_where);

                    where = try self.parseNestedWhere();

                    continue;
                }

                if (seen_where) {
                    self.failAt(name);

                    return error.ExpectedRightBrace;
                }

                _ = try self.expect(.colon, error.ExpectedColon);

                const pattern = try self.parseNodePattern(.allowed);
                try list.append(self.allocator, .{
                    .relation = patternRelation(name.lexeme),
                    .pattern = pattern,
                    .range = .{ .start = name.range.start, .end = pattern.range.end },
                });
            }

            end = self.current.range.end;

            try self.advance();

            fields = try list.toOwnedSlice(self.allocator);

            absent_fields = try absents.toOwnedSlice(self.allocator);
        }

        return .{
            .subject = subject,
            .pattern = .{
                .node_kind = node.value,
                .capture = capture,
                .fields = fields,
                .absent_fields = absent_fields,
                .range = .{ .start = node.range.start, .end = end },
            },
            .where = where,
            .range = .{ .start = subject.range.start, .end = end },
        };
    }

    fn parseNestedWhere(self: *Parser) Error![]const ast.Expression {
        const start = try self.expect(.left_brace, error.ExpectedLeftBrace);
        var expressions: std.ArrayList(ast.Expression) = .empty;
        while (self.current.kind != .right_brace) {
            if (self.current.kind == .eof) {
                self.failAt(self.current);

                return error.ExpectedRightBrace;
            }

            if (compositionKeyword(self.current) != null) {
                self.failAt(self.current);

                return error.NestedComposition;
            }

            try expressions.append(self.allocator, try self.parseExpression());
        }

        try self.advance();

        if (expressions.items.len == 0) {
            self.failAt(start);

            return error.EmptyWhere;
        }

        return expressions.toOwnedSlice(self.allocator);
    }

    fn parseEmit(self: *Parser, start: Token) Error!ast.Emit {
        const capture = try self.expectCapture();

        _ = try self.expect(.left_brace, error.ExpectedLeftBrace);

        try self.expectKeyword(.message, error.ExpectedMessage);

        const message = try self.parseString();

        var fix: ?ast.Fix = null;
        var suggestions: std.ArrayList(ast.Suggestion) = .empty;
        while (self.current.kind != .right_brace) {
            const clause = try self.expectSymbol(error.ExpectedRightBrace);
            if (isKeyword(clause, .fix)) {
                if (fix != null) {
                    self.failAt(clause);

                    return error.DuplicateFix;
                }

                fix = try self.parseFix(clause);
            } else if (isKeyword(clause, .suggest)) {
                try suggestions.append(self.allocator, try self.parseSuggestion(clause));
            } else {
                self.failAt(clause);

                return error.UnknownClause;
            }
        }

        const end = try self.expect(.right_brace, error.ExpectedRightBrace);

        return .{
            .capture = capture,
            .message = message,
            .fix = fix,
            .suggestions = try suggestions.toOwnedSlice(self.allocator),
            .range = .{ .start = start.range.start, .end = end.range.end },
        };
    }

    fn parseFix(self: *Parser, start: Token) Error!ast.Fix {
        const safety_token = try self.expectSymbol(error.ExpectedSafety);
        const safety: ast.FixSafety = if (isKeyword(safety_token, .safe))
            .safe
        else if (isKeyword(safety_token, .unsafe))
            .unsafe
        else {
            self.failAt(safety_token);

            return error.ExpectedSafety;
        };

        const target = try self.parseOptionalCapture();
        const template = try self.parseStringLiteral();

        return .{
            .safety = safety,
            .target = target,
            .template = template.value,
            .range = .{ .start = start.range.start, .end = template.range.end },
        };
    }

    fn parseSuggestion(self: *Parser, start: Token) Error!ast.Suggestion {
        const label = try self.parseString();
        const target = try self.parseOptionalCapture();
        const template = try self.parseStringLiteral();

        return .{
            .label = label,
            .target = target,
            .template = template.value,
            .range = .{ .start = start.range.start, .end = template.range.end },
        };
    }

    fn parseExpression(self: *Parser) Error!ast.Expression {
        return self.parseOr();
    }

    fn parseOr(self: *Parser) Error!ast.Expression {
        var left = try self.parseAnd();
        while (self.current.kind == .pipe_pipe) {
            try self.advance();

            left = try self.logical(.@"or", left, try self.parseAnd());
        }

        return left;
    }

    fn parseAnd(self: *Parser) Error!ast.Expression {
        var left = try self.parseMembership();
        while (self.current.kind == .amp_amp) {
            try self.advance();

            left = try self.logical(.@"and", left, try self.parseMembership());
        }

        return left;
    }

    fn parseMembership(self: *Parser) Error!ast.Expression {
        const left = try self.parseCompare();
        var negated = false;
        if (isKeyword(self.current, .not)) {
            if (!isKeyword(try self.peek(), .in)) return left;
            try self.advance();

            negated = true;
        } else if (!isKeyword(self.current, .in)) {
            return left;
        }

        try self.advance();

        const values = try self.parseSetLiteral();
        return .{ .membership = .{
            .subject = try self.createExpression(left),
            .values = values.items,
            .negated = negated,
            .range = .{ .start = expressionStart(left), .end = values.end },
        } };
    }

    fn parseSetLiteral(self: *Parser) Error!struct { items: []const ast.StringLiteral, end: tokenizer.Position } {
        _ = try self.expect(.left_bracket, error.ExpectedLeftBracket);
        var items: std.ArrayList(ast.StringLiteral) = .empty;
        while (self.current.kind != .right_bracket) {
            if (self.current.kind == .eof) {
                self.failAt(self.current);

                return error.ExpectedRightBracket;
            }
            try items.append(self.allocator, try self.parseStringLiteral());

            if (!try self.consume(.comma)) break;
        }

        const end = try self.expect(.right_bracket, error.ExpectedRightBracket);
        if (items.items.len == 0) {
            self.failAt(end);

            return error.EmptySetLiteral;
        }

        return .{ .items = try items.toOwnedSlice(self.allocator), .end = end.range.end };
    }

    fn parseCompare(self: *Parser) Error!ast.Expression {
        var left = try self.parseUnary();
        while (compareOp(self.current.kind)) |op| {
            try self.advance();

            left = try self.compare(op, left, try self.parseUnary());
        }

        return left;
    }

    fn parseUnary(self: *Parser) Error!ast.Expression {
        if (self.current.kind == .bang) {
            const token = self.current;
            try self.advance();

            const expression = try self.parseUnary();

            return .{ .negate = .{
                .expression = try self.createExpression(expression),
                .range = .{ .start = token.range.start, .end = expressionEnd(expression) },
            } };
        }

        return self.parsePrimary();
    }

    fn parsePrimary(self: *Parser) Error!ast.Expression {
        switch (self.current.kind) {
            .capture => return .{ .capture = try self.expectCapture() },
            .string => return .{ .string = try self.parseStringLiteral() },
            .number => return .{ .number = try self.parseNumberLiteral() },
            .symbol => return self.parseSymbolExpression(),
            .left_paren => {
                try self.advance();
                const expression = try self.parseExpression();
                _ = try self.expect(.right_paren, error.ExpectedRightParen);
                return expression;
            },
            else => {
                self.failAt(self.current);

                return error.InvalidExpression;
            },
        }
    }

    fn parseSymbolExpression(self: *Parser) Error!ast.Expression {
        const name = try self.expectSymbol(error.ExpectedSymbol);
        if (!try self.consume(.left_paren)) {
            self.failAt(name);

            return error.InvalidExpression;
        }

        return self.parseCall(name);
    }

    fn parseCall(self: *Parser, name: Token) Error!ast.Expression {
        var args: std.ArrayList(ast.Expression) = .empty;
        if (self.current.kind != .right_paren) {
            try args.append(self.allocator, try self.parseArgument());
            while (try self.consume(.comma)) {
                try args.append(self.allocator, try self.parseArgument());
            }
        }

        const end = try self.expect(.right_paren, error.ExpectedRightParen);

        return .{ .call = .{
            .name = name.lexeme,
            .args = try args.toOwnedSlice(self.allocator),
            .range = .{ .start = name.range.start, .end = end.range.end },
        } };
    }

    fn parseArgument(self: *Parser) Error!ast.Expression {
        if (self.current.kind != .symbol) return self.parseExpression();
        const name = try self.expectSymbol(error.ExpectedSymbol);
        if (try self.consume(.left_paren)) return self.parseCall(name);

        return .{ .symbol = .{ .name = name.lexeme, .range = name.range } };
    }

    fn parseOptionalCapture(self: *Parser) Error!?ast.Capture {
        if (self.current.kind != .capture) return null;

        return try self.expectCapture();
    }

    fn parseNumberLiteral(self: *Parser) Error!ast.NumberLiteral {
        const token = try self.expect(.number, error.InvalidNumber);
        const value = std.fmt.parseInt(u32, token.lexeme, 10) catch {
            self.failAt(token);

            return error.InvalidNumber;
        };

        return .{ .value = value, .range = token.range };
    }

    fn parseStringLiteral(self: *Parser) Error!ast.StringLiteral {
        const token = try self.expect(.string, error.ExpectedString);
        var decoded: std.ArrayList(u8) = .empty;
        var index: usize = 1;
        while (index + 1 < token.lexeme.len) {
            const c = token.lexeme[index];
            if (!bytes.isLexemeByte(c, .backslash)) {
                try decoded.append(self.allocator, c);
                index += 1;

                continue;
            }

            index += 1;
            try decoded.append(self.allocator, bytes.decodedEscape(token.lexeme[index]).?);
            index += 1;
        }

        return .{ .value = try decoded.toOwnedSlice(self.allocator), .range = token.range };
    }

    fn parseString(self: *Parser) Error![]const u8 {
        return (try self.parseStringLiteral()).value;
    }

    fn expectCapture(self: *Parser) Error!ast.Capture {
        const token = try self.expect(.capture, error.ExpectedCapture);

        return .{ .name = token.lexeme[1..], .range = token.range };
    }

    fn expectKeyword(self: *Parser, keyword: Keyword, failure: Error) Error!void {
        const token = try self.expectSymbol(failure);
        if (isKeyword(token, keyword)) return;
        self.failAt(token);

        return failure;
    }

    fn currentIs(self: Parser, keyword: Keyword) bool {
        return isKeyword(self.current, keyword);
    }

    fn expectSymbol(self: *Parser, failure: Error) Error!Token {
        return self.expect(.symbol, failure);
    }

    fn expect(self: *Parser, kind: TokenKind, failure: Error) Error!Token {
        if (self.current.kind != kind) {
            self.failAt(self.current);

            return failure;
        }

        const token = self.current;
        try self.advance();

        return token;
    }

    fn consume(self: *Parser, kind: TokenKind) Error!bool {
        if (self.current.kind != kind) return false;
        try self.advance();

        return true;
    }

    fn advance(self: *Parser) Error!void {
        self.current = try self.tokenizer.next();
    }

    fn peek(self: *Parser) Error!Token {
        var ahead = self.tokenizer;

        return ahead.next();
    }

    fn rejectDuplicate(self: *Parser, token: Token, seen: *bool) Error!void {
        if (seen.*) {
            self.failAt(token);

            return error.DuplicateClause;
        }

        seen.* = true;
    }

    fn logical(self: *Parser, op: ast.LogicalOp, left: ast.Expression, right: ast.Expression) Error!ast.Expression {
        return .{ .logical = .{
            .op = op,
            .left = try self.createExpression(left),
            .right = try self.createExpression(right),
            .range = expressionRange(left, right),
        } };
    }

    fn compare(self: *Parser, op: ast.CompareOp, left: ast.Expression, right: ast.Expression) Error!ast.Expression {
        return .{ .compare = .{
            .op = op,
            .left = try self.createExpression(left),
            .right = try self.createExpression(right),
            .range = expressionRange(left, right),
        } };
    }

    fn createExpression(self: *Parser, expression: ast.Expression) Error!*const ast.Expression {
        const pointer = try self.allocator.create(ast.Expression);
        pointer.* = expression;
        return pointer;
    }

    fn failAt(self: *Parser, token: Token) void {
        self.diag.* = .{ .line = token.range.start.line, .column = token.range.start.column };
    }
};

fn compositionKeyword(token: Token) ?Keyword {
    if (token.kind != .symbol) return null;
    if (isKeyword(token, .inside)) return .inside;
    if (isKeyword(token, .has)) return .has;
    if (isKeyword(token, .parent)) return .parent;
    if (isKeyword(token, .follows)) return .follows;
    if (isKeyword(token, .precedes)) return .precedes;
    if (isKeyword(token, .between)) return .between;
    if (isKeyword(token, .count)) return .count;
    if (isKeyword(token, .not)) return .not;

    return null;
}

fn compositionOp(keyword: Keyword) ?ast.CompositionOp {
    return switch (keyword) {
        .inside => .inside,
        .has => .has,
        .parent => .parent,
        .follows => .follows,
        .precedes => .precedes,
        .between => .between,
        else => null,
    };
}

fn hasAnonymousRoot(pattern: ast.NodePattern) bool {
    return switch (pattern.node_kind) {
        .anonymous => true,
        .symbol => false,
        .alternation => |branches| blk: {
            for (branches) |branch| {
                if (hasAnonymousRoot(branch)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn patternRelation(name: []const u8) ast.PatternRelation {
    if (std.mem.eql(u8, name, "child")) return .child;
    if (std.mem.eql(u8, name, "children")) return .children;

    return .{ .field = name };
}

fn isKeyword(token: Token, keyword: Keyword) bool {
    return std.mem.eql(u8, token.lexeme, @tagName(keyword));
}

fn keywordFromToken(token: Token) ?Keyword {
    inline for (std.meta.fields(Keyword)) |field| {
        const keyword: Keyword = @enumFromInt(field.value);

        if (isKeyword(token, keyword)) return keyword;
    }

    return null;
}

fn isRuleId(id: []const u8) bool {
    if (bytes.isLexemeByte(id[0], .dash)) return false;

    return !bytes.isLexemeByte(id[id.len - 1], .dash);
}

fn compareOp(kind: TokenKind) ?ast.CompareOp {
    return switch (kind) {
        .equal_equal => .eq,
        .bang_equal => .ne,
        .greater => .gt,
        .greater_equal => .ge,
        .less => .lt,
        .less_equal => .le,
        else => null,
    };
}

fn lastRangeEnd(capture: ?ast.Capture, token: Token) tokenizer.Position {
    if (capture) |value| return value.range.end;
    return token.range.end;
}

fn expressionRange(left: ast.Expression, right: ast.Expression) tokenizer.Range {
    return .{ .start = expressionStart(left), .end = expressionEnd(right) };
}

fn expressionStart(expression: ast.Expression) tokenizer.Position {
    return switch (expression) {
        .capture => |value| value.range.start,
        .symbol => |value| value.range.start,
        .string => |value| value.range.start,
        .number => |value| value.range.start,
        .call => |value| value.range.start,
        .compare => |value| value.range.start,
        .logical => |value| value.range.start,
        .negate => |value| value.range.start,
        .membership => |value| value.range.start,
    };
}

fn expressionEnd(expression: ast.Expression) tokenizer.Position {
    return switch (expression) {
        .capture => |value| value.range.end,
        .symbol => |value| value.range.end,
        .string => |value| value.range.end,
        .number => |value| value.range.end,
        .call => |value| value.range.end,
        .compare => |value| value.range.end,
        .logical => |value| value.range.end,
        .negate => |value| value.range.end,
        .membership => |value| value.range.end,
    };
}

test "parser: parses one valid local rule" {
    const parse = @import("dsl-test").utils.parse;
    const expectFieldRelation = @import("dsl-test").matchers.expectFieldRelation;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-console {
        \\  lang ts, tsx
        \\  match call_expression @call {
        \\    function: member_expression @member
        \\  }
        \\  where { text(@member) == "console.log" }
        \\  emit @call { message "Avoid console.log" }
        \\}
    , &diag);

    try std.testing.expectEqual(@as(usize, 1), file.rules.len);
    try std.testing.expectEqualStrings("no-console", file.rules[0].id);
    try std.testing.expectEqual(ast.RuleKind.local, file.rules[0].kind);
    try std.testing.expectEqual(@as(usize, 2), file.rules[0].languages.len);
    try std.testing.expectEqualStrings("ts", file.rules[0].languages[0]);
    try std.testing.expectEqualStrings("tsx", file.rules[0].languages[1]);
    try std.testing.expectEqual(ast.Severity.@"error", file.rules[0].severity);
    try std.testing.expectEqualStrings("call", file.rules[0].emit.capture.name);
    try std.testing.expectEqualStrings("Avoid console.log", file.rules[0].emit.message);

    const match = file.rules[0].match.?.node;
    try std.testing.expectEqualStrings("call_expression", match.node_kind.symbol);
    try std.testing.expectEqualStrings("call", match.capture.?.name);
    try std.testing.expectEqual(@as(usize, 1), match.fields.len);
    try expectFieldRelation("function", match.fields[0].relation);
    try std.testing.expectEqualStrings("member_expression", match.fields[0].pattern.node_kind.symbol);
    try std.testing.expectEqualStrings("member", match.fields[0].pattern.capture.?.name);

    const expression = file.rules[0].where[0].expression.compare;
    try std.testing.expectEqual(ast.CompareOp.eq, expression.op);
    try std.testing.expectEqualStrings("text", expression.left.*.call.name);
    try std.testing.expectEqualStrings("console.log", expression.right.*.string.value);
}

test "parser: parses multiple rules" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule first {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "first" }
        \\}
        \\rule second {
        \\  lang go
        \\  match identifier @id
        \\  emit @id { message "second" }
        \\}
    , &diag);

    try std.testing.expectEqual(@as(usize, 2), file.rules.len);
    try std.testing.expectEqualStrings("first", file.rules[0].id);
    try std.testing.expectEqualStrings("second", file.rules[1].id);
}

test "parser: rejects empty files" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRule, parse(arena.allocator(), "", &diag));
    try std.testing.expectEqual(@as(u32, 1), diag.line);
    try std.testing.expectEqual(@as(u32, 1), diag.column);
}

test "parser: rejects unknown top level forms" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRule, parse(arena.allocator(), "lang ts", &diag));
    try std.testing.expectEqual(@as(u32, 1), diag.line);
    try std.testing.expectEqual(@as(u32, 1), diag.column);
}

test "parser: rejects unknown clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.UnknownClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  nope yes
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 3), diag.line);
    try std.testing.expectEqual(@as(u32, 3), diag.column);
}

test "parser: rejects duplicate singleton clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  lang tsx
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 3), diag.line);
    try std.testing.expectEqual(@as(u32, 3), diag.column);
}

test "parser: rejects missing required clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag_emit: Diagnostic = .{};
    try std.testing.expectError(error.MissingEmit, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\}
    , &diag_emit));

    var diag_lang: Diagnostic = .{};
    try std.testing.expectError(error.MissingLanguage, parse(arena.allocator(),
        \\rule bad {
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &diag_lang));

    var diag_match: Diagnostic = .{};
    try std.testing.expectError(error.MissingMatch, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  emit @id { message "bad" }
        \\}
    , &diag_match));
}

test "parser: rejects malformed matcher fields" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedColon, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match call_expression @call {
        \\    function member_expression @member
        \\  }
        \\  emit @call { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 4), diag.line);
    try std.testing.expectEqual(@as(u32, 14), diag.column);
}

test "parser: decodes strings" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule escaped {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "a\\b\"c\nd\re\t" }
        \\}
    , &diag);

    try std.testing.expectEqualStrings("a\\b\"c\nd\re\t", file.rules[0].emit.message);
}

test "parser: parses optional clauses in any order" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule configured {
        \\  severity warn
        \\  exclude paths "vendor/**", generated
        \\  match identifier @id
        \\  kind local
        \\  emit @id { message "configured" }
        \\  lang ts
        \\}
    , &diag);

    const rule = file.rules[0];
    try std.testing.expectEqual(ast.RuleKind.local, rule.kind);
    try std.testing.expectEqual(ast.Severity.warn, rule.severity);
    try std.testing.expectEqual(@as(usize, 2), rule.exclude_paths.len);
    try std.testing.expectEqualStrings("vendor/**", rule.exclude_paths[0]);
    try std.testing.expectEqualStrings("generated", rule.exclude_paths[1]);
}

test "parser: parses project rules without lang and match" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule repository-isolation {
        \\  kind project
        \\  where { imports(@source) > 0 }
        \\  emit @source { message "Repository boundary violated" }
        \\}
    , &diag);

    const rule = file.rules[0];
    try std.testing.expectEqual(ast.RuleKind.project, rule.kind);
    try std.testing.expectEqual(@as(usize, 0), rule.languages.len);
    try std.testing.expectEqual(@as(?ast.Match, null), rule.match);
    try std.testing.expectEqual(@as(usize, 1), rule.where.len);
}

test "parser: parses match kind clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule function-too-long {
        \\  lang ts
        \\  match kind function @function
        \\  emit @function { message "Function too long" }
        \\}
    , &diag);

    const match = file.rules[0].match.?.kind;
    try std.testing.expectEqualStrings("function", match.kind);
    try std.testing.expectEqualStrings("function", match.capture.?.name);
}

test "parser: parses nested matcher fields" {
    const parse = @import("dsl-test").utils.parse;
    const expectFieldRelation = @import("dsl-test").matchers.expectFieldRelation;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule nested {
        \\  lang ts
        \\  match call_expression @call {
        \\    function: member_expression @member {
        \\      object: identifier @receiver
        \\    }
        \\  }
        \\  emit @call { message "nested" }
        \\}
    , &diag);

    const member = file.rules[0].match.?.node.fields[0].pattern;
    try std.testing.expectEqual(@as(usize, 1), member.fields.len);
    try expectFieldRelation("object", member.fields[0].relation);
    try std.testing.expectEqualStrings("identifier", member.fields[0].pattern.node_kind.symbol);
    try std.testing.expectEqualStrings("receiver", member.fields[0].pattern.capture.?.name);
}

test "parser: parses anonymous token matcher fields" {
    const parse = @import("dsl-test").utils.parse;
    const expectFieldRelation = @import("dsl-test").matchers.expectFieldRelation;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule logical-operator {
        \\  lang ts
        \\  match binary_expression @match {
        \\    operator: "&&"
        \\  }
        \\  emit @match { message "logical operator" }
        \\}
    , &diag);

    const operator = file.rules[0].match.?.node.fields[0];
    try expectFieldRelation("operator", operator.relation);
    try std.testing.expectEqualStrings("&&", operator.pattern.node_kind.anonymous);
}

test "parser: parses alternation matchers" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule function-like {
        \\  lang ts
        \\  match [function_declaration, function_expression, arrow_function] @match
        \\  emit @match { message "function-like" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 3), branches.len);
    try std.testing.expectEqualStrings("function_declaration", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("function_expression", branches[1].node_kind.symbol);
    try std.testing.expectEqualStrings("arrow_function", branches[2].node_kind.symbol);
    try std.testing.expectEqualStrings("match", file.rules[0].match.?.node.capture.?.name);
}

test "parser: parses nested alternation matchers" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule exits {
        \\  lang ts
        \\  match statement_block @body {
        \\    child: [return_statement, throw_statement] @exit
        \\  }
        \\  emit @body { message "exit" }
        \\}
    , &diag);

    const field = file.rules[0].match.?.node.fields[0];
    try std.testing.expectEqual(ast.PatternRelation.child, field.relation);
    const branches = field.pattern.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("return_statement", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("throw_statement", branches[1].node_kind.symbol);
    try std.testing.expectEqualStrings("exit", field.pattern.capture.?.name);
}

test "parser: expands pattern fragments at the match root" {
    const parse = @import("dsl-test").utils.parse;
    const expectFieldRelation = @import("dsl-test").matchers.expectFieldRelation;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\pattern callable = [function_declaration, method_declaration]
        \\rule uses-fragment {
        \\  lang go
        \\  match $callable @match {
        \\    body: block
        \\  }
        \\  emit @match { message "callable" }
        \\}
    , &diag);

    const node = file.rules[0].match.?.node;
    try std.testing.expectEqualStrings("match", node.capture.?.name);
    const branches = node.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("function_declaration", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("method_declaration", branches[1].node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 1), node.fields.len);
    try expectFieldRelation("body", node.fields[0].relation);
}

test "parser: expands pattern fragments in field position" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\pattern repoReceiver = [type_identifier @recv, pointer_type { child: type_identifier @recv }]
        \\rule repo-rule {
        \\  lang go
        \\  match method_declaration @match {
        \\    receiver: parameter_list {
        \\      child: parameter_declaration {
        \\        type: $repoReceiver
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "repo" }
        \\}
    , &diag);

    const receiver = file.rules[0].match.?.node.fields[0].pattern;
    const param = receiver.fields[0].pattern;
    const branches = param.fields[0].pattern.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("recv", branches[0].capture.?.name);
    try std.testing.expectEqualStrings("pointer_type", branches[1].node_kind.symbol);
}

test "parser: fragments reference earlier fragments" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\pattern namedType = type_identifier @recv
        \\pattern receiverType = [$namedType, pointer_type { child: $namedType }]
        \\rule repo-rule {
        \\  lang go
        \\  match parameter_declaration @match {
        \\    type: $receiverType
        \\  }
        \\  emit @match { message "repo" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.fields[0].pattern.node_kind.alternation;
    try std.testing.expectEqualStrings("type_identifier", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("recv", branches[0].capture.?.name);
    try std.testing.expectEqualStrings("recv", branches[1].fields[0].pattern.capture.?.name);
}

test "parser: rejects unknown fragments" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.UnknownFragment, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match $nope @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects duplicate fragments" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateFragment, parse(arena.allocator(),
        \\pattern callable = function_declaration
        \\pattern callable = method_declaration
        \\rule bad {
        \\  lang go
        \\  match $callable @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects unused fragments" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.UnusedFragment, parse(arena.allocator(),
        \\pattern callable = function_declaration
        \\rule bad {
        \\  lang go
        \\  match method_declaration @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects capture conflicts on fragment references" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.FragmentCaptureConflict, parse(arena.allocator(),
        \\pattern named = function_declaration @fn
        \\rule bad {
        \\  lang go
        \\  match $named @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects anonymous-rooted fragments at the match root" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedSymbol, parse(arena.allocator(),
        \\pattern voidOp = "void"
        \\rule bad {
        \\  lang ts
        \\  match $voidOp @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: parses negated field assertions" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-return-type {
        \\  lang go
        \\  match function_declaration @match {
        \\    name: identifier @name
        \\    !result
        \\  }
        \\  emit @match { message "no return type" }
        \\}
    , &diag);

    const node = file.rules[0].match.?.node;
    try std.testing.expectEqual(@as(usize, 1), node.fields.len);
    try std.testing.expectEqual(@as(usize, 1), node.absent_fields.len);
    try std.testing.expectEqualStrings("result", node.absent_fields[0]);
}

test "parser: parses negated fields inside alternation branches" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-return-type {
        \\  lang go
        \\  match [function_declaration { !result }, method_declaration { !result }] @match
        \\  emit @match { message "no return type" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.node_kind.alternation;
    try std.testing.expectEqualStrings("result", branches[0].absent_fields[0]);
    try std.testing.expectEqualStrings("result", branches[1].absent_fields[0]);
}

test "parser: parses negated fields in nested matchers" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule has-untyped {
        \\  lang go
        \\  match source_file @match
        \\  where {
        \\    has @match function_declaration { !result }
        \\  }
        \\  emit @match { message "has an untyped function" }
        \\}
    , &diag);

    const matcher = file.rules[0].where[0].composition.matcher;
    try std.testing.expectEqual(@as(usize, 1), matcher.pattern.absent_fields.len);
    try std.testing.expectEqualStrings("result", matcher.pattern.absent_fields[0]);
}

test "parser: rejects negated pseudo-relations" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var child_diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidNegatedField, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match function_declaration @match { !child }
        \\  emit @match { message "bad" }
        \\}
    , &child_diag));

    var children_diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidNegatedField, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match function_declaration @match { !children }
        \\  emit @match { message "bad" }
        \\}
    , &children_diag));
}

test "parser: parses subtree alternation branches" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule repo-receiver {
        \\  lang go
        \\  match method_declaration @match {
        \\    receiver: [type_identifier @recv, pointer_type { child: type_identifier @recv }]
        \\  }
        \\  emit @match { message "repo receiver" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.fields[0].pattern.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("type_identifier", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("recv", branches[0].capture.?.name);
    try std.testing.expectEqual(@as(usize, 0), branches[0].fields.len);
    try std.testing.expectEqualStrings("pointer_type", branches[1].node_kind.symbol);
    try std.testing.expectEqual(@as(?ast.Capture, null), branches[1].capture);
    try std.testing.expectEqual(ast.PatternRelation.child, branches[1].fields[0].relation);
    try std.testing.expectEqualStrings("type_identifier", branches[1].fields[0].pattern.node_kind.symbol);
    try std.testing.expectEqualStrings("recv", branches[1].fields[0].pattern.capture.?.name);
}

test "parser: parses anonymous alternation branches in field position" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-unary-keywords {
        \\  lang ts
        \\  match unary_expression @match {
        \\    operator: ["void", "delete"]
        \\  }
        \\  emit @match { message "unary keyword" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.fields[0].pattern.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("void", branches[0].node_kind.anonymous);
    try std.testing.expectEqualStrings("delete", branches[1].node_kind.anonymous);
}

test "parser: tolerates trailing commas in alternation matchers" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule function-like {
        \\  lang go
        \\  match [
        \\    function_declaration,
        \\    method_declaration,
        \\  ] @match
        \\  emit @match { message "function-like" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("function_declaration", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("method_declaration", branches[1].node_kind.symbol);
}

test "parser: parses nested alternation branches" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule indirect-type {
        \\  lang go
        \\  match parameter_declaration @match {
        \\    type: [type_identifier, [pointer_type, slice_type]]
        \\  }
        \\  emit @match { message "indirect type" }
        \\}
    , &diag);

    const branches = file.rules[0].match.?.node.fields[0].pattern.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("type_identifier", branches[0].node_kind.symbol);
    const inner = branches[1].node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), inner.len);
    try std.testing.expectEqualStrings("pointer_type", inner[0].node_kind.symbol);
    try std.testing.expectEqualStrings("slice_type", inner[1].node_kind.symbol);
}

test "parser: rejects anonymous alternation branches at match root" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedSymbol, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match [identifier, "&&"] @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: parses positional children relations" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule positional {
        \\  lang ts
        \\  match statement_block @body {
        \\    child: expression_statement @first
        \\    children: return_statement @return
        \\  }
        \\  emit @body { message "positional" }
        \\}
    , &diag);

    const fields = file.rules[0].match.?.node.fields;
    try std.testing.expectEqual(ast.PatternRelation.child, fields[0].relation);
    try std.testing.expectEqual(ast.PatternRelation.children, fields[1].relation);
    try std.testing.expectEqualStrings("expression_statement", fields[0].pattern.node_kind.symbol);
    try std.testing.expectEqualStrings("return_statement", fields[1].pattern.node_kind.symbol);
}

test "parser: rejects top-level anonymous token matchers" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedSymbol, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match "&&" @match
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects malformed alternation matchers" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var empty_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedSymbol, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match [] @match
        \\  emit @match { message "bad" }
        \\}
    , &empty_diag));

    var comma_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRightBracket, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match [identifier call_expression] @match
        \\  emit @match { message "bad" }
        \\}
    , &comma_diag));

    var close_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRightBracket, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match [identifier, call_expression @match
        \\  emit @match { message "bad" }
        \\}
    , &close_diag));
}

test "parser: parses multiple predicates in one where block" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule predicates {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    text(@id) != "allowed"
        \\    length(@id) >= 3
        \\  }
        \\  emit @id { message "predicate failed" }
        \\}
    , &diag);

    try std.testing.expectEqual(@as(usize, 2), file.rules[0].where.len);
    try std.testing.expectEqual(ast.CompareOp.ne, file.rules[0].where[0].expression.compare.op);
    try std.testing.expectEqual(ast.CompareOp.ge, file.rules[0].where[1].expression.compare.op);
}

test "parser: rejects duplicate where clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { text(@id) != "allowed" }
        \\  where { length(@id) >= 3 }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 5), diag.line);
    try std.testing.expectEqual(@as(u32, 3), diag.column);
}

test "parser: rejects empty where blocks" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.EmptyWhere, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 4), diag.line);
    try std.testing.expectEqual(@as(u32, 9), diag.column);
}

test "parser: parses logical precedence and negation" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule logic {
        \\  lang ts
        \\  match identifier @id
        \\  where { !capture(@ignored) || text(@id) == "a" && length(@id) < 10 }
        \\  emit @id { message "logic" }
        \\}
    , &diag);

    const expression = file.rules[0].where[0].expression.logical;
    try std.testing.expectEqual(ast.LogicalOp.@"or", expression.op);
    try std.testing.expectEqualStrings("capture", expression.left.*.negate.expression.*.call.name);
    try std.testing.expectEqual(ast.LogicalOp.@"and", expression.right.*.logical.op);
}

test "parser: parses parenthesized expressions and number literals" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule grouped {
        \\  lang ts
        \\  match identifier @id
        \\  where { (length(@id) <= 120) && args(@id) > 2 }
        \\  emit @id { message "grouped" }
        \\}
    , &diag);

    const expression = file.rules[0].where[0].expression.logical;
    try std.testing.expectEqual(ast.LogicalOp.@"and", expression.op);
    try std.testing.expectEqual(ast.CompareOp.le, expression.left.*.compare.op);
    try std.testing.expectEqual(@as(u32, 120), expression.left.*.compare.right.*.number.value);
    try std.testing.expectEqual(ast.CompareOp.gt, expression.right.*.compare.op);
    try std.testing.expectEqual(@as(u32, 2), expression.right.*.compare.right.*.number.value);
}

test "parser: parses rule ids with underscores" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no_console {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "underscored" }
        \\}
    , &diag);

    try std.testing.expectEqualStrings("no_console", file.rules[0].id);
}

test "parser: rejects invalid rule ids" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var leading_dash: Diagnostic = .{};
    try std.testing.expectError(error.InvalidRuleId, parse(arena.allocator(),
        \\rule -bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &leading_dash));

    var trailing_dash: Diagnostic = .{};
    try std.testing.expectError(error.InvalidRuleId, parse(arena.allocator(),
        \\rule bad- {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &trailing_dash));
}

test "parser: rejects invalid kind and severity values" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var kind_diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidKind, parse(arena.allocator(),
        \\rule bad {
        \\  kind global
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &kind_diag));

    var severity_diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidSeverity, parse(arena.allocator(),
        \\rule bad {
        \\  severity info
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &severity_diag));
}

test "parser: rejects duplicate match emit severity kind and exclude clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var match_diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  match identifier @other
        \\  emit @id { message "bad" }
        \\}
    , &match_diag));

    var emit_diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\  emit @id { message "bad" }
        \\}
    , &emit_diag));

    var severity_diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  severity warn
        \\  severity error
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &severity_diag));

    var kind_diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  kind local
        \\  kind project
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &kind_diag));

    var exclude_diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  exclude paths vendor
        \\  exclude paths generated
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
        \\}
    , &exclude_diag));
}

test "parser: rejects malformed rule and emit blocks" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var rule_brace_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedLeftBrace, parse(arena.allocator(), "rule bad lang ts", &rule_brace_diag));

    var emit_capture_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedCapture, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit id { message "bad" }
        \\}
    , &emit_capture_diag));

    var emit_message_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedMessage, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { title "bad" }
        \\}
    , &emit_message_diag));

    var emit_string_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedString, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message bad }
        \\}
    , &emit_string_diag));
}

test "parser: rejects unclosed blocks and expressions" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var rule_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRightBrace, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id { message "bad" }
    , &rule_diag));

    var matcher_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRightBrace, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match call_expression @call {
        \\    function: identifier @id
    , &matcher_diag));

    var misplaced_clause_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedColon, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match call_expression @call {
        \\    function: identifier @id
        \\  emit @call { message "bad" }
        \\}
    , &misplaced_clause_diag));

    var paren_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRightParen, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { text(@id == "bad" }
        \\  emit @id { message "bad" }
        \\}
    , &paren_diag));
}

test "parser: parses bare symbol call arguments" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule repository-isolation {
        \\  kind project
        \\  where { endsWith(field(@call, receiver), "Repository") }
        \\  emit @call { message "repositories can only be called by repositories" }
        \\}
    , &diag);

    const call = file.rules[0].where[0].expression.call;
    try std.testing.expectEqualStrings("endsWith", call.name);
    try std.testing.expectEqual(@as(usize, 2), call.args.len);
    const field = call.args[0].call;
    try std.testing.expectEqualStrings("field", field.name);
    try std.testing.expectEqualStrings("call", field.args[0].capture.name);
    try std.testing.expectEqualStrings("receiver", field.args[1].symbol.name);
    try std.testing.expectEqualStrings("Repository", call.args[1].string.value);
}

test "parser: rejects invalid expressions" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var bare_symbol_diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidExpression, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { text }
        \\  emit @id { message "bad" }
        \\}
    , &bare_symbol_diag));

    var missing_rhs_diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidExpression, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { text(@id) == }
        \\  emit @id { message "bad" }
        \\}
    , &missing_rhs_diag));
}

test "parser: parses inside composition with a nested where" {
    const parse = @import("dsl-test").utils.parse;
    const expectFieldRelation = @import("dsl-test").matchers.expectFieldRelation;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-console-outside-logger {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    not inside @match class_declaration {
        \\      name: type_identifier @class_name
        \\      where {
        \\        text(@class_name) == "Logger"
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "console is only allowed inside Logger" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.inside, composition.op);
    try std.testing.expectEqual(true, composition.negated);
    try std.testing.expectEqualStrings("match", composition.matcher.subject.name);
    try std.testing.expectEqualStrings("class_declaration", composition.matcher.pattern.node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 1), composition.matcher.pattern.fields.len);
    try expectFieldRelation("name", composition.matcher.pattern.fields[0].relation);
    try std.testing.expectEqualStrings("class_name", composition.matcher.pattern.fields[0].pattern.capture.?.name);
    try std.testing.expectEqual(@as(usize, 1), composition.matcher.where.len);
    const nested = composition.matcher.where[0].compare;
    try std.testing.expectEqual(ast.CompareOp.eq, nested.op);
    try std.testing.expectEqualStrings("Logger", nested.right.*.string.value);
}

test "parser: parses any groups of composition predicates" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule contextual {
        \\  lang go
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    any {
        \\      inside @match if_statement
        \\      inside @match for_statement
        \\    }
        \\  }
        \\  emit @match { message "contextual" }
        \\}
    , &diag);

    const group = file.rules[0].where[0].group;
    try std.testing.expectEqual(ast.GroupOp.any, group.op);
    try std.testing.expectEqual(@as(usize, 2), group.predicates.len);
    try std.testing.expectEqual(ast.CompositionOp.inside, group.predicates[0].composition.op);
    try std.testing.expectEqual(ast.CompositionOp.inside, group.predicates[1].composition.op);
    try std.testing.expectEqualStrings("if_statement", group.predicates[0].composition.matcher.pattern.node_kind.symbol);
}

test "parser: parses all groups nested inside any" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule contextual {
        \\  lang go
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    any {
        \\      all {
        \\        inside @match if_statement
        \\        text(@fn) == "panic"
        \\      }
        \\      text(@fn) == "log"
        \\    }
        \\  }
        \\  emit @match { message "contextual" }
        \\}
    , &diag);

    const group = file.rules[0].where[0].group;
    try std.testing.expectEqual(ast.GroupOp.any, group.op);
    try std.testing.expectEqual(@as(usize, 2), group.predicates.len);
    const inner = group.predicates[0].group;
    try std.testing.expectEqual(ast.GroupOp.all, inner.op);
    try std.testing.expectEqual(@as(usize, 2), inner.predicates.len);
    try std.testing.expectEqual(ast.CompositionOp.inside, inner.predicates[0].composition.op);
    try std.testing.expectEqual(ast.CompareOp.eq, inner.predicates[1].expression.compare.op);
    try std.testing.expectEqual(ast.CompareOp.eq, group.predicates[1].expression.compare.op);
}

test "parser: rejects empty predicate groups" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.EmptyWhere, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match call_expression @match
        \\  where {
        \\    any { }
        \\  }
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: parses has with an alternation matcher" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-empty-catch {
        \\  lang ts
        \\  match catch_clause @match {
        \\    body: statement_block @body
        \\  }
        \\  where {
        \\    not has @body [throw_statement, call_expression]
        \\  }
        \\  emit @match { message "catch block must handle or rethrow the error" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.has, composition.op);
    try std.testing.expectEqual(true, composition.negated);
    try std.testing.expectEqualStrings("body", composition.matcher.subject.name);
    const branches = composition.matcher.pattern.node_kind.alternation;
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("throw_statement", branches[0].node_kind.symbol);
    try std.testing.expectEqualStrings("call_expression", branches[1].node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 0), composition.matcher.where.len);
}

test "parser: parses has without negation alongside expressions" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule has-panic {
        \\  lang go
        \\  match function_declaration @match {
        \\    name: identifier @name
        \\  }
        \\  where {
        \\    text(@name) == "process"
        \\    has @match call_expression {
        \\      function: identifier @fn
        \\      where {
        \\        text(@fn) == "panic"
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "process must not panic" }
        \\}
    , &diag);

    try std.testing.expectEqual(@as(usize, 2), file.rules[0].where.len);
    try std.testing.expectEqual(ast.CompareOp.eq, file.rules[0].where[0].expression.compare.op);
    const composition = file.rules[0].where[1].composition;
    try std.testing.expectEqual(ast.CompositionOp.has, composition.op);
    try std.testing.expectEqual(false, composition.negated);
    try std.testing.expectEqualStrings("panic", composition.matcher.where[0].compare.right.*.string.value);
}

test "parser: parses not parent composition" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-void {
        \\  lang ts
        \\  match unary_expression @match {
        \\    operator: "void"
        \\  }
        \\  where {
        \\    not parent @match expression_statement
        \\  }
        \\  emit @match { message "void is not allowed" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.parent, composition.op);
    try std.testing.expectEqual(true, composition.negated);
    try std.testing.expectEqualStrings("match", composition.matcher.subject.name);
    try std.testing.expectEqualStrings("expression_statement", composition.matcher.pattern.node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 0), composition.matcher.pattern.fields.len);
}

test "parser: parses inside composition with an until boundary" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-defer-in-loop {
        \\  lang go
        \\  match defer_statement @match
        \\  where {
        \\    inside @match for_statement until func_literal
        \\  }
        \\  emit @match { message "defer in loop" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.inside, composition.op);
    try std.testing.expectEqual(false, composition.negated);
    try std.testing.expectEqualStrings("for_statement", composition.matcher.pattern.node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 1), composition.until.len);
    try std.testing.expectEqualStrings("func_literal", composition.until[0]);
}

test "parser: parses not inside with multiple until boundary kinds" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule boundary-pair {
        \\  lang go
        \\  match defer_statement @match
        \\  where {
        \\    not inside @match for_statement until func_literal, method_declaration
        \\  }
        \\  emit @match { message "boundary pair" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.inside, composition.op);
    try std.testing.expectEqual(true, composition.negated);
    try std.testing.expectEqual(@as(usize, 2), composition.until.len);
    try std.testing.expectEqualStrings("func_literal", composition.until[0]);
    try std.testing.expectEqualStrings("method_declaration", composition.until[1]);
}

test "parser: parses follows composition" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule lock-then-unlock {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    follows @match expression_statement
        \\  }
        \\  emit @match { message "lock then unlock" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.follows, composition.op);
    try std.testing.expectEqual(false, composition.negated);
    try std.testing.expectEqualStrings("match", composition.matcher.subject.name);
    try std.testing.expectEqualStrings("expression_statement", composition.matcher.pattern.node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 0), composition.until.len);
}

test "parser: parses precedes composition" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule defer-after-open {
        \\  lang go
        \\  match defer_statement @match
        \\  where {
        \\    precedes @match short_var_declaration
        \\  }
        \\  emit @match { message "defer after open" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.precedes, composition.op);
    try std.testing.expectEqual(false, composition.negated);
    try std.testing.expectEqualStrings("short_var_declaration", composition.matcher.pattern.node_kind.symbol);
}

test "parser: parses negated follows and precedes" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule sequenced {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    not follows @match return_statement
        \\    not precedes @match return_statement
        \\  }
        \\  emit @match { message "sequenced" }
        \\}
    , &diag);

    const follows = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.follows, follows.op);
    try std.testing.expectEqual(true, follows.negated);
    const precedes = file.rules[0].where[1].composition;
    try std.testing.expectEqual(ast.CompositionOp.precedes, precedes.op);
    try std.testing.expectEqual(true, precedes.negated);
}

test "parser: parses follows with a nested capture and where" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule unlock-follows-lock {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    not follows @match expression_statement {
        \\      child: call_expression {
        \\        function: selector_expression {
        \\          field: field_identifier @unlock
        \\        }
        \\      }
        \\      where {
        \\        text(@unlock) in ["Unlock", "RUnlock"]
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "lock without unlock" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.follows, composition.op);
    try std.testing.expectEqual(true, composition.negated);
    try std.testing.expectEqualStrings("expression_statement", composition.matcher.pattern.node_kind.symbol);
    try std.testing.expectEqual(@as(usize, 1), composition.matcher.pattern.fields.len);
    try std.testing.expectEqual(@as(usize, 1), composition.matcher.where.len);
    const membership = composition.matcher.where[0].membership;
    try std.testing.expectEqual(false, membership.negated);
    try std.testing.expectEqual(@as(usize, 2), membership.values.len);
    try std.testing.expectEqualStrings("Unlock", membership.values[0].value);
}

test "parser: parses follows inside an any group" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule sequenced {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    any {
        \\      follows @match return_statement
        \\      precedes @match return_statement
        \\    }
        \\  }
        \\  emit @match { message "sequenced" }
        \\}
    , &diag);

    const group = file.rules[0].where[0].group;
    try std.testing.expectEqual(ast.GroupOp.any, group.op);
    try std.testing.expectEqual(@as(usize, 2), group.predicates.len);
    try std.testing.expectEqual(ast.CompositionOp.follows, group.predicates[0].composition.op);
    try std.testing.expectEqual(ast.CompositionOp.precedes, group.predicates[1].composition.op);
}

test "parser: rejects until on follows" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidExpression, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    follows @match return_statement until func_literal
        \\  }
        \\  emit @match { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 5), diag.line);
    try std.testing.expectEqual(@as(u32, 37), diag.column);
}

test "parser: rejects follows inside a nested where" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.NestedComposition, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    has @match call_expression {
        \\      where {
        \\        follows @match return_statement
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 7), diag.line);
    try std.testing.expectEqual(@as(u32, 9), diag.column);
}

test "parser: rejects follows without a subject capture" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedCapture, parse(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    follows return_statement
        \\  }
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: parses in membership with a trailing comma" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-weak-assertions {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      property: property_identifier @name
        \\    }
        \\  }
        \\  where {
        \\    text(@name) in [
        \\      "toBeNull",
        \\      "toBeTruthy",
        \\    ]
        \\  }
        \\  emit @match { message "weak assertion" }
        \\}
    , &diag);

    const membership = file.rules[0].where[0].expression.membership;
    try std.testing.expectEqual(false, membership.negated);
    try std.testing.expectEqualStrings("text", membership.subject.*.call.name);
    try std.testing.expectEqual(@as(usize, 2), membership.values.len);
    try std.testing.expectEqualStrings("toBeNull", membership.values[0].value);
    try std.testing.expectEqualStrings("toBeTruthy", membership.values[1].value);
}

test "parser: parses not in membership" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule allowlist {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    text(@name) not in ["toEqual", "toStrictEqual"]
        \\  }
        \\  emit @match { message "not allowlisted" }
        \\}
    , &diag);

    const membership = file.rules[0].where[0].expression.membership;
    try std.testing.expectEqual(true, membership.negated);
    try std.testing.expectEqual(@as(usize, 2), membership.values.len);
    try std.testing.expectEqualStrings("toEqual", membership.values[0].value);
}

test "parser: rejects an empty set literal" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.EmptySetLiteral, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    text(@name) in []
        \\  }
        \\  emit @match { message "bad" }
        \\}
    , &diag));
}

test "parser: parses count with a comparison" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule too-many-returns {
        \\  lang ts
        \\  match function_declaration @match
        \\  where {
        \\    count @match return_statement > 3
        \\  }
        \\  emit @match { message "function has too many return statements" }
        \\}
    , &diag);

    const count = file.rules[0].where[0].count;
    try std.testing.expectEqualStrings("match", count.matcher.subject.name);
    try std.testing.expectEqualStrings("return_statement", count.matcher.pattern.node_kind.symbol);
    try std.testing.expectEqual(ast.CompareOp.gt, count.op);
    try std.testing.expectEqual(@as(u32, 3), count.value);
}

test "parser: parses fact exists queries before the project kind clause" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule method-owner {
        \\  match method @method
        \\  where {
        \\    exists class @owner {
        \\      where {
        \\        all {
        \\          field(@owner, name) == field(@method, container)
        \\          not exists import @generated
        \\        }
        \\      }
        \\    }
        \\  }
        \\  kind project
        \\  emit @method { message "method has an owner" }
        \\}
    , &diag);

    const exists = file.rules[0].where[0].fact_exists;
    try std.testing.expectEqual(false, exists.negated);
    try std.testing.expectEqualStrings("class", exists.query.fact);
    try std.testing.expectEqualStrings("owner", exists.query.capture.name);
    try std.testing.expectEqual(@as(usize, 1), exists.query.where.len);

    const group = exists.query.where[0].group;
    try std.testing.expectEqual(ast.GroupOp.all, group.op);
    try std.testing.expectEqual(@as(usize, 2), group.predicates.len);
    try std.testing.expectEqualStrings("field", group.predicates[0].expression.compare.left.*.call.name);
    try std.testing.expectEqual(true, group.predicates[1].fact_exists.negated);
    try std.testing.expectEqualStrings("import", group.predicates[1].fact_exists.query.fact);
    try std.testing.expectEqual(@as(usize, 0), group.predicates[1].fact_exists.query.where.len);
}

test "parser: parses fact count queries with recursive predicates" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule classes-per-file {
        \\  kind project
        \\  match class @class
        \\  where {
        \\    count class @peer {
        \\      where {
        \\        field(@peer, path) == field(@class, path)
        \\        exists method @method {
        \\          where {
        \\            field(@method, container) == field(@peer, name)
        \\          }
        \\        }
        \\      }
        \\    } > 1
        \\  }
        \\  emit @class { message "more than one class" }
        \\}
    , &diag);

    const count = file.rules[0].where[0].fact_count;
    try std.testing.expectEqualStrings("class", count.query.fact);
    try std.testing.expectEqualStrings("peer", count.query.capture.name);
    try std.testing.expectEqual(@as(usize, 2), count.query.where.len);
    try std.testing.expectEqualStrings("method", count.query.where[1].fact_exists.query.fact);
    try std.testing.expectEqual(@as(usize, 1), count.query.where[1].fact_exists.query.where.len);
    try std.testing.expectEqual(ast.CompareOp.gt, count.op);
    try std.testing.expectEqual(@as(u32, 1), count.value);
}

test "parser: rejects not without inside or has" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedComposition, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    not count @id return_statement > 3
        \\  }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 5), diag.line);
    try std.testing.expectEqual(@as(u32, 9), diag.column);
}

test "parser: rejects count without a comparison" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedComparison, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    count @id return_statement
        \\  }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 6), diag.line);
    try std.testing.expectEqual(@as(u32, 3), diag.column);
}

test "parser: rejects composition inside a nested where" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.NestedComposition, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    inside @id class_declaration {
        \\      where {
        \\        has @id return_statement
        \\      }
        \\    }
        \\  }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
    try std.testing.expectEqual(@as(u32, 7), diag.line);
    try std.testing.expectEqual(@as(u32, 9), diag.column);
}

test "parser: rejects duplicate nested where clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    inside @id class_declaration {
        \\      where { text(@id) == "a" }
        \\      where { text(@id) == "b" }
        \\    }
        \\  }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects fields after a nested where" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedRightBrace, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    inside @id class_declaration {
        \\      where { text(@id) == "a" }
        \\      name: type_identifier @name
        \\    }
        \\  }
        \\  emit @id { message "bad" }
        \\}
    , &diag));
}

test "parser: parses a fix clause with the default target" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule prefer-number-parseint {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "Prefer Number.parseInt"
        \\    fix safe "Number.parseInt"
        \\  }
        \\}
    , &diag);

    const fix = file.rules[0].emit.fix.?;
    try std.testing.expectEqual(ast.FixSafety.safe, fix.safety);
    try std.testing.expectEqual(@as(?ast.Capture, null), fix.target);
    try std.testing.expectEqualStrings("Number.parseInt", fix.template);
    try std.testing.expectEqual(@as(usize, 0), file.rules[0].emit.suggestions.len);
}

test "parser: parses an unsafe fix targeting another capture" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule bad-cast {
        \\  lang ts
        \\  match as_expression @match {
        \\    child: predefined_type @t
        \\  }
        \\  emit @match {
        \\    message "bad cast"
        \\    fix unsafe @t "unknown"
        \\  }
        \\}
    , &diag);

    const fix = file.rules[0].emit.fix.?;
    try std.testing.expectEqual(ast.FixSafety.unsafe, fix.safety);
    try std.testing.expectEqualStrings("t", fix.target.?.name);
    try std.testing.expectEqualStrings("unknown", fix.template);
}

test "parser: parses repeated suggestions preserving order" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-any {
        \\  lang ts
        \\  match identifier @id {
        \\    child: predefined_type @t
        \\  }
        \\  emit @id {
        \\    message "no any"
        \\    suggest "use unknown" @t "unknown"
        \\    suggest "keep it" "{text(@id)}"
        \\  }
        \\}
    , &diag);

    const suggestions = file.rules[0].emit.suggestions;
    try std.testing.expectEqual(@as(usize, 2), suggestions.len);
    try std.testing.expectEqualStrings("use unknown", suggestions[0].label);
    try std.testing.expectEqualStrings("t", suggestions[0].target.?.name);
    try std.testing.expectEqualStrings("unknown", suggestions[0].template);
    try std.testing.expectEqualStrings("keep it", suggestions[1].label);
    try std.testing.expectEqual(@as(?ast.Capture, null), suggestions[1].target);
    try std.testing.expectEqualStrings("{text(@id)}", suggestions[1].template);
    try std.testing.expectEqual(@as(?ast.Fix, null), file.rules[0].emit.fix);
}

test "parser: parses an empty fix template as a deletion" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-thing {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "remove it"
        \\    fix safe ""
        \\  }
        \\}
    , &diag);

    try std.testing.expectEqualStrings("", file.rules[0].emit.fix.?.template);
}

test "parser: rejects malformed fix and suggest clauses" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var safety_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedSafety, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "bad"
        \\    fix "Number.parseInt"
        \\  }
        \\}
    , &safety_diag));

    var duplicate_diag: Diagnostic = .{};
    try std.testing.expectError(error.DuplicateFix, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "bad"
        \\    fix safe "a"
        \\    fix safe "b"
        \\  }
        \\}
    , &duplicate_diag));

    var order_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedMessage, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    fix safe "a"
        \\    message "bad"
        \\  }
        \\}
    , &order_diag));

    var template_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedString, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "bad"
        \\    fix safe
        \\  }
        \\}
    , &template_diag));

    var label_diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedString, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "bad"
        \\    suggest @id "unknown"
        \\  }
        \\}
    , &label_diag));

    var clause_diag: Diagnostic = .{};
    try std.testing.expectError(error.UnknownClause, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  emit @id {
        \\    message "bad"
        \\    title "extra"
        \\  }
        \\}
    , &clause_diag));
}

test "parser: parses between composition with two subjects" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule no-await-in-transaction {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\    child: expression_statement @commit
        \\  }
        \\  where {
        \\    not between @begin @commit expression_statement
        \\  }
        \\  emit @block { message "no await between begin and commit" }
        \\}
    , &diag);

    const composition = file.rules[0].where[0].composition;
    try std.testing.expectEqual(ast.CompositionOp.between, composition.op);
    try std.testing.expectEqual(true, composition.negated);
    try std.testing.expectEqualStrings("begin", composition.matcher.subject.name);
    try std.testing.expectEqualStrings("commit", composition.second.?.name);
    try std.testing.expectEqualStrings("expression_statement", composition.matcher.pattern.node_kind.symbol);
}

test "parser: parses between inside an any group" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule bracketed {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\    child: expression_statement @commit
        \\  }
        \\  where {
        \\    any {
        \\      between @begin @commit return_statement
        \\      between @begin @commit throw_statement
        \\    }
        \\  }
        \\  emit @block { message "bracketed" }
        \\}
    , &diag);

    const group = file.rules[0].where[0].group;
    try std.testing.expectEqual(@as(usize, 2), group.predicates.len);
    try std.testing.expectEqual(ast.CompositionOp.between, group.predicates[0].composition.op);
    try std.testing.expectEqualStrings("commit", group.predicates[0].composition.second.?.name);
}

test "parser: leaves second subject unset for follows and precedes" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    const file = try parse(arena.allocator(),
        \\rule sequenced {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    follows @match return_statement
        \\  }
        \\  emit @match { message "sequenced" }
        \\}
    , &diag);

    try std.testing.expectEqual(@as(?ast.Capture, null), file.rules[0].where[0].composition.second);
}

test "parser: rejects between with a single subject" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.ExpectedCapture, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\  }
        \\  where {
        \\    between @begin expression_statement
        \\  }
        \\  emit @block { message "bad" }
        \\}
    , &diag));
}

test "parser: rejects between inside a nested where" {
    const parse = @import("dsl-test").utils.parse;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostic = .{};
    try std.testing.expectError(error.NestedComposition, parse(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\    child: expression_statement @commit
        \\  }
        \\  where {
        \\    has @block call_expression {
        \\      where {
        \\        between @begin @commit expression_statement
        \\      }
        \\    }
        \\  }
        \\  emit @block { message "bad" }
        \\}
    , &diag));
}
