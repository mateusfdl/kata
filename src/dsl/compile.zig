const std = @import("std");
const mvzr = @import("mvzr");

const ast = @import("ast.zig");
const bytes = @import("bytes.zig");
const lower = @import("lower.zig");
const scalar_compile = @import("scalar_compile.zig");
const tokenizer = @import("tokenizer.zig");
const diagnostic = @import("engine").diagnostic;
const dsl_parser = @import("parser.zig");
const expr = @import("engine").expr;
const family = @import("engine").family;
const language = @import("engine").language;
const OwnedArena = @import("shared").owned_arena.OwnedArena;
const query = @import("engine").query;
const rule = @import("engine").rule;
const ReusableArena = @import("shared").reusable_arena.ReusableArena;

pub const Error = error{
    OutOfMemory,
    QueryCompileFailed,
    UnknownLanguage,
    UnsupportedMatch,
    UnsupportedPredicate,
    UnsupportedPlaceholder,
    UnknownCapture,
    UnknownMeasure,
    EmitCaptureConflict,
    EmitCaptureMissingInBranch,
    FixCaptureMissingInBranch,
    InvalidRegex,
    InvalidStringComparison,
    ReservedCapture,
};

const ScalarError = Error;

pub const RawError = Error || dsl_parser.Error || error{
    RuleIdMismatch,
    UndeclaredLanguage,
    ProjectRuleInLocalDir,
};

const nested_root_capture = "kata-nested-root";

const Compiler = struct {
    arena: std.mem.Allocator,
    lang: language.Name,
    diag: *rule.Diagnostic,
    adapter: *const family.Adapter,
    rule_id: []const u8 = "",
    captures: []const []const u8 = &.{},

    fn fail(self: *Compiler, detail: []const u8) void {
        self.diag.* = .{ .lang = self.lang, .rule_id = self.rule_id, .detail = detail };
    }
};

const ScalarAdapter = struct {
    pub const Context = Compiler;
    pub const Error = ScalarError;
    pub const Operand = rule.PredicateOperand;
    pub const Predicate = rule.Predicate;
    pub const any_of_detail = "anyOf and noneOf expect (text(@capture), \"a\", \"b\", ...)";
    pub const membership_detail = "in expects text(@capture) on the left";
    pub const compare_has_numeric_fallback = true;

    const ExtraCallHandler = *const fn (*Compiler, ast.Call, bool) ScalarError!?rule.Predicate;
    pub const extra_call_dispatch = std.StaticStringMap(ExtraCallHandler).initComptime(.{
        .{ bytes.call_capture, capturedScalarPredicate },
    });

    pub fn allocator(ctx: *Compiler) std.mem.Allocator {
        return ctx.arena;
    }

    pub fn textOperand(ctx: *Compiler, expression: ast.Expression) ScalarError!?rule.PredicateOperand {
        switch (expression) {
            .string => |string| return .{ .string = try ctx.arena.dupe(u8, string.value) },
            .call => |call| {
                if (!std.mem.eql(u8, call.name, bytes.call_text)) return null;
                if (call.args.len != 1 or call.args[0] != .capture) {
                    return failWith(ctx, "text expects one capture argument", call.range);
                }

                return .{ .capture = try resolveCapture(ctx, call.args[0].capture.name) };
            },
            else => return null,
        }
    }

    pub fn literalOperand(ctx: *Compiler, value: []const u8) ScalarError!rule.PredicateOperand {
        return .{ .string = try ctx.arena.dupe(u8, value) };
    }

    pub fn isAnyOfSubject(operand: rule.PredicateOperand) bool {
        return operand == .capture;
    }

    pub fn literalValue(operand: rule.PredicateOperand) ?[]const u8 {
        return switch (operand) {
            .capture => null,
            .string => |value| value,
        };
    }

    pub fn operandEql(left: rule.PredicateOperand, right: rule.PredicateOperand) bool {
        return switch (left) {
            .capture => |capture| right == .capture and capture == right.capture,
            .string => |value| right == .string and std.mem.eql(u8, value, right.string),
        };
    }

    pub fn emit(op: scalar_compile.Operation, args: []rule.PredicateOperand) rule.Predicate {
        return switch (op) {
            .eq => .{ .eq = args },
            .not_eq => .{ .not_eq = args },
            .any_of => .{ .any_of = args },
            .not_any_of => .{ .not_any_of = args },
            .starts_with => .{ .starts_with = args },
            .not_starts_with => .{ .not_starts_with = args },
            .ends_with => .{ .ends_with = args },
            .not_ends_with => .{ .not_ends_with = args },
            .contains => .{ .contains = args },
            .not_contains => .{ .not_contains = args },
            .glob => .{ .glob = args },
            .not_glob => .{ .not_glob = args },
        };
    }

    pub fn emitRegex(
        ctx: *Compiler,
        subject: rule.PredicateOperand,
        pattern: []const u8,
        regex: mvzr.Regex,
        negated: bool,
    ) ScalarError!rule.Predicate {
        const args = try ctx.arena.alloc(rule.PredicateOperand, 2);
        args[0] = subject;
        args[1] = .{ .string = pattern };
        const predicate: rule.RegexPredicate = .{ .args = args, .regex = regex };
        return if (negated) .{ .not_match = predicate } else .{ .match = predicate };
    }

    pub fn report(ctx: *Compiler, detail: []const u8, _: tokenizer.Range) void {
        ctx.fail(detail);
    }

    pub fn failWith(ctx: *Compiler, detail: []const u8, range: tokenizer.Range) ScalarError {
        report(ctx, detail, range);
        return error.UnsupportedPredicate;
    }

    fn capturedScalarPredicate(ctx: *Compiler, call: ast.Call, negated: bool) ScalarError!?rule.Predicate {
        if (call.args.len != 1 or call.args[0] != .capture) {
            return failWith(ctx, "capture expects one capture argument", call.range);
        }

        const args = try ctx.arena.alloc(rule.PredicateOperand, 1);
        args[0] = .{ .capture = try resolveCapture(ctx, call.args[0].capture.name) };
        return if (negated) .{ .not_captured = args } else .{ .captured = args };
    }
};

const Scalar = scalar_compile.ScalarCompiler(ScalarAdapter);

pub fn compileRaws(
    allocator: std.mem.Allocator,
    lang: language.Name,
    raws: []const rule.RawRule,
    diag: *rule.Diagnostic,
) RawError!?rule.CompiledRule {
    var parse_arena = ReusableArena.init(allocator);
    defer parse_arena.deinit();
    const arena = parse_arena.allocator();

    var rules: std.ArrayList(ast.Rule) = .empty;
    for (raws) |raw| {
        try rules.appendSlice(arena, try parseRaw(arena, lang, raw, diag));
    }

    if (rules.items.len == 0) {
        const parse_generation = parse_arena.generation();
        parse_arena.reset();
        std.debug.assert(parse_arena.generation() == parse_generation + 1);
        return null;
    }

    const compiled = try compile(allocator, lang, .{ .rules = rules.items }, diag);
    const parse_generation = parse_arena.generation();
    parse_arena.reset();
    std.debug.assert(parse_arena.generation() == parse_generation + 1);
    return compiled;
}

fn parseRaw(
    arena: std.mem.Allocator,
    lang: language.Name,
    raw: rule.RawRule,
    diag: *rule.Diagnostic,
) RawError![]const ast.Rule {
    var parse_diag: dsl_parser.Diagnostic = .{};
    const file = parseSource(arena, raw.source, &parse_diag) catch |err| {
        diag.* = .{
            .lang = lang,
            .rule_id = raw.id,
            .detail = "invalid rule syntax",
            .line = parse_diag.line,
            .column = parse_diag.column,
        };

        return err;
    };
    for (file.rules) |r| {
        if (r.kind == .project) {
            diag.* = .{ .lang = lang, .rule_id = raw.id, .detail = "project rules are not supported yet" };
            return error.ProjectRuleInLocalDir;
        }

        if (!std.mem.eql(u8, r.id, raw.id)) {
            diag.* = .{ .lang = lang, .rule_id = raw.id, .detail = "rule id does not match the file name" };
            return error.RuleIdMismatch;
        }

        if (!includesLanguage(r, lang)) {
            diag.* = .{ .lang = lang, .rule_id = raw.id, .detail = "rule does not declare this language" };
            return error.UndeclaredLanguage;
        }
    }

    return file.rules;
}

fn parseSource(
    arena: std.mem.Allocator,
    source: []const u8,
    parse_diag: *dsl_parser.Diagnostic,
) dsl_parser.Error!ast.File {
    var p = try dsl_parser.Parser.init(arena, source, parse_diag);

    return p.parseFile();
}

pub fn compile(
    allocator: std.mem.Allocator,
    lang: language.Name,
    file: ast.File,
    diag: *rule.Diagnostic,
) Error!rule.CompiledRule {
    const owned_arena = try OwnedArena.create(allocator);
    errdefer owned_arena.deinit();
    const arena = owned_arena.allocator();

    var ctx: Compiler = .{ .arena = arena, .lang = lang, .diag = diag, .adapter = family.of(lang.family()) };

    var patterns: std.ArrayList(rule.CompiledPattern) = .empty;
    for (file.rules) |*r| {
        ctx.rule_id = r.id;
        try validateLanguages(&ctx, r.*);
        if (r.kind == .project) continue;
        if (!includesLanguage(r.*, lang)) continue;

        try patterns.append(arena, try compileRule(&ctx, r.*));
    }

    const compiled = try patterns.toOwnedSlice(arena);

    return .{
        .patterns = compiled,
        .needs_measures = rule.needsMeasures(compiled),
        .arena = owned_arena,
    };
}

fn compileRule(ctx: *Compiler, r: ast.Rule) Error!rule.CompiledPattern {
    ctx.rule_id = r.id;
    const pattern = switch (r.match.?) {
        .node => |node| node,
        .kind => {
            ctx.fail("match kind is not supported yet");
            return error.UnsupportedMatch;
        },
    };

    const emit_name = r.emit.capture.name;
    if (!captureExists(pattern, emit_name)) {
        ctx.fail("emit capture not found in match");

        return error.UnknownCapture;
    }

    if (!guaranteedCapture(pattern, emit_name)) {
        ctx.fail("emit capture must be bound in every alternation branch");

        return error.EmitCaptureMissingInBranch;
    }

    if (!std.mem.eql(u8, emit_name, rule.match_capture) and captureExists(pattern, rule.match_capture)) {
        ctx.fail("rule emits another capture but also binds @match");

        return error.EmitCaptureConflict;
    }

    var lowerer = lower.Lowerer.init(ctx.arena, ctx.adapter);
    const lowered_pattern = lowerer.lowerPattern(pattern) catch |err| return mapLowerError(ctx, err);
    const lowered = lowerer.finish(lowered_pattern) catch |err| return mapLowerError(ctx, err);
    ctx.captures = lowered.capture_names;

    const meta = try compilePattern(ctx, r);

    return .{
        .pattern = lowered.pattern,
        .capture_count = lowered.capture_names.len,
        .match_capture_id = lowered.idForName(emit_name),
        .meta = meta,
    };
}

fn mapLowerError(ctx: *Compiler, err: lower.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnknownNodeKind, error.UnknownField => {
            ctx.fail("node kind or field is invalid for the grammar");
            return error.QueryCompileFailed;
        },
        error.AnonymousWithChildren => {
            ctx.fail("anonymous tokens cannot have child patterns");
            return error.UnsupportedMatch;
        },
        error.TooManyCaptures => {
            ctx.fail("too many captures in a single match");
            return error.QueryCompileFailed;
        },
    };
}

fn validateLanguages(ctx: *Compiler, r: ast.Rule) Error!void {
    for (r.languages) |name| {
        if (language.Name.fromString(name) == null) {
            ctx.fail("unknown language");

            return error.UnknownLanguage;
        }
    }
}

fn includesLanguage(r: ast.Rule, lang: language.Name) bool {
    for (r.languages) |name| {
        if (language.Name.fromString(name)) |resolved| {
            if (resolved == lang) return true;
        }
    }

    return false;
}

fn captureExists(pattern: ast.NodePattern, name: []const u8) bool {
    if (pattern.capture) |capture| {
        if (std.mem.eql(u8, capture.name, name)) return true;
    }

    if (pattern.node_kind == .alternation) {
        for (pattern.node_kind.alternation) |branch| {
            if (captureExists(branch, name)) return true;
        }
    }

    for (pattern.fields) |field| {
        if (captureExists(field.pattern, name)) return true;
    }

    return false;
}

fn guaranteedCapture(pattern: ast.NodePattern, name: []const u8) bool {
    if (pattern.capture) |capture| {
        if (std.mem.eql(u8, capture.name, name)) return true;
    }

    if (pattern.node_kind == .alternation) {
        const all = for (pattern.node_kind.alternation) |branch| {
            if (!guaranteedCapture(branch, name)) break false;
        } else true;
        if (all) return true;
    }

    for (pattern.fields) |field| {
        if (guaranteedCapture(field.pattern, name)) return true;
    }

    return false;
}

fn compilePattern(ctx: *Compiler, r: ast.Rule) Error!rule.PatternMeta {
    var predicates: std.ArrayList(rule.Predicate) = .empty;
    for (r.where) |predicate| {
        try translatePredicate(ctx, predicate, &predicates);
    }

    return .{
        .predicates = try predicates.toOwnedSlice(ctx.arena),
        .message = try compileMessage(ctx, r.emit.message),
        .fix = try compileFix(ctx, r),
        .suggestions = try compileSuggestions(ctx, r),
        .rule_id = try ctx.arena.dupe(u8, r.id),
        .exclude_paths = try bytes.dupeAll(ctx.arena, r.exclude_paths),
        .severity = switch (r.severity) {
            .@"error" => .@"error",
            .warn => .warn,
        },
    };
}

fn translatePredicate(
    ctx: *Compiler,
    predicate: ast.Predicate,
    out: *std.ArrayList(rule.Predicate),
) Error!void {
    switch (predicate) {
        .expression => |expression| try translateExpression(ctx, expression, out),
        .composition => |composition| try out.append(ctx.arena, try compositionPredicate(ctx, composition)),
        .count => |count| try out.append(ctx.arena, try countPredicate(ctx, count)),
        .group => |group| try out.append(ctx.arena, try groupPredicate(ctx, group)),
        .fact_exists, .fact_count => {
            ctx.fail("project fact queries are not supported in local rules");

            return error.UnsupportedPredicate;
        },
    }
}

fn groupPredicate(ctx: *Compiler, group: ast.Group) Error!rule.Predicate {
    var members: std.ArrayList(rule.Predicate) = .empty;
    if (group.op == .all) {
        for (group.predicates) |member| {
            try translatePredicate(ctx, member, &members);
        }

        return .{ .all_group = try members.toOwnedSlice(ctx.arena) };
    }
    for (group.predicates) |member| {
        var conjuncts: std.ArrayList(rule.Predicate) = .empty;
        try translatePredicate(ctx, member, &conjuncts);

        if (conjuncts.items.len == 1) {
            try members.append(ctx.arena, conjuncts.items[0]);
        } else {
            try members.append(ctx.arena, .{ .all_group = try conjuncts.toOwnedSlice(ctx.arena) });
        }
    }

    return .{ .any_group = try members.toOwnedSlice(ctx.arena) };
}

fn compositionPredicate(ctx: *Compiler, composition: ast.Composition) Error!rule.Predicate {
    const op: rule.PredicateOp = switch (composition.op) {
        .inside => if (composition.negated) .not_inside else .inside,
        .has => if (composition.negated) .not_has else .has,
        .parent => if (composition.negated) .not_parent else .parent,
        .follows => if (composition.negated) .not_follows else .follows,
        .precedes => if (composition.negated) .not_precedes else .precedes,
        .between => if (composition.negated) .not_between else .between,
    };

    const pred: rule.NestedPredicate = .{
        .args = try compositionArgs(ctx, composition),
        .matcher = try compileNestedMatcher(ctx, composition.matcher),
        .until_kinds = try untilKinds(ctx, composition.until),
    };

    return switch (op) {
        .inside => .{ .inside = pred },
        .not_inside => .{ .not_inside = pred },
        .has => .{ .has = pred },
        .not_has => .{ .not_has = pred },
        .parent => .{ .parent = pred },
        .not_parent => .{ .not_parent = pred },
        .follows => .{ .follows = pred },
        .not_follows => .{ .not_follows = pred },
        .precedes => .{ .precedes = pred },
        .not_precedes => .{ .not_precedes = pred },
        .between => .{ .between = pred },
        .not_between => .{ .not_between = pred },
        else => unreachable,
    };
}

fn countPredicate(ctx: *Compiler, count: ast.CountPredicate) Error!rule.Predicate {
    return .{ .count = .{
        .args = try subjectArgs(ctx, count.matcher),
        .matcher = try compileNestedMatcher(ctx, count.matcher),
        .compare = .{ .op = compareOp(count.op), .value = count.value },
    } };
}

fn untilKinds(ctx: *Compiler, names: []const []const u8) Error![]const u16 {
    if (names.len == 0) return &.{};

    var ids: std.ArrayList(u16) = .empty;
    var lowerer = lower.Lowerer.init(ctx.arena, ctx.adapter);

    for (names) |name| {
        const members = lowerer.resolveKindMembers(name) catch |err| return mapLowerError(ctx, err);

        try ids.appendSlice(ctx.arena, members);
    }

    return ids.toOwnedSlice(ctx.arena);
}

fn subjectArgs(ctx: *Compiler, matcher: ast.NestedMatcher) Error![]rule.PredicateOperand {
    const args = try ctx.arena.alloc(rule.PredicateOperand, 1);
    args[0] = .{ .capture = try resolveCapture(ctx, matcher.subject.name) };

    return args;
}

fn compositionArgs(ctx: *Compiler, composition: ast.Composition) Error![]rule.PredicateOperand {
    const second = composition.second orelse return subjectArgs(ctx, composition.matcher);

    const args = try ctx.arena.alloc(rule.PredicateOperand, 2);
    args[0] = .{ .capture = try resolveCapture(ctx, composition.matcher.subject.name) };
    args[1] = .{ .capture = try resolveCapture(ctx, second.name) };

    return args;
}

fn compileNestedMatcher(ctx: *Compiler, matcher: ast.NestedMatcher) Error!*const rule.NestedMatcher {
    if (captureExists(matcher.pattern, nested_root_capture)) {
        ctx.fail(nested_root_capture ++ " is a reserved capture");

        return error.ReservedCapture;
    }

    var pattern = matcher.pattern;
    if (pattern.capture == null) pattern.capture = .{ .name = nested_root_capture, .range = pattern.range };
    const root_name = pattern.capture.?.name;

    var lowerer = lower.Lowerer.init(ctx.arena, ctx.adapter);
    const lowered_pattern = lowerer.lowerPattern(pattern) catch |err| return mapLowerError(ctx, err);
    const lowered = lowerer.finish(lowered_pattern) catch |err| return mapLowerError(ctx, err);

    const outer_captures = ctx.captures;
    ctx.captures = lowered.capture_names;
    defer ctx.captures = outer_captures;

    var predicates: std.ArrayList(rule.Predicate) = .empty;
    for (matcher.where) |expression| {
        try translateExpression(ctx, expression, &predicates);
    }

    const out = try ctx.arena.create(rule.NestedMatcher);
    out.* = .{
        .pattern = lowered.pattern,
        .capture_count = lowered.capture_names.len,
        .root_capture_id = lowered.idForName(root_name).?,
        .predicates = try predicates.toOwnedSlice(ctx.arena),
    };

    return out;
}

fn translateExpression(
    ctx: *Compiler,
    expression: ast.Expression,
    out: *std.ArrayList(rule.Predicate),
) Error!void {
    if (expression == .logical and expression.logical.op == .@"and") {
        try translateExpression(ctx, expression.logical.left.*, out);
        try translateExpression(ctx, expression.logical.right.*, out);

        return;
    }

    if (try Scalar.predicateFrom(ctx, expression, false)) |pred| {
        try out.append(ctx.arena, pred);

        return;
    }

    if (try numericExpression(ctx, expression)) |value| {
        const pointer = try ctx.arena.create(expr.Expr);
        pointer.* = value;
        try out.append(ctx.arena, .{ .where = pointer });

        return;
    }

    ctx.fail("unsupported where expression");

    return error.UnsupportedPredicate;
}

const deferred_calls = std.StaticStringMap(void).initComptime(.{
    .{ bytes.call_text, {} },
    .{ bytes.call_capture, {} },
    .{ bytes.call_matches, {} },
    .{ bytes.call_starts_with, {} },
    .{ bytes.call_ends_with, {} },
    .{ bytes.call_contains, {} },
});

fn numericExpression(ctx: *Compiler, expression: ast.Expression) Error!?expr.Expr {
    switch (expression) {
        .compare => |c| {
            const left = (try numericTerm(ctx, c.left.*)) orelse return null;
            const right = (try numericTerm(ctx, c.right.*)) orelse return null;

            return .{ .compare = .{ .op = compareOp(c.op), .left = left, .right = right } };
        },
        .logical => |logical| {
            const left = (try numericExpression(ctx, logical.left.*)) orelse return null;
            const right = (try numericExpression(ctx, logical.right.*)) orelse return null;
            const items = try ctx.arena.alloc(expr.Expr, 2);

            items[0] = left;
            items[1] = right;

            return switch (logical.op) {
                .@"and" => .{ .all = items },
                .@"or" => .{ .any = items },
            };
        },
        .negate => |negate| {
            const inner = (try numericExpression(ctx, negate.expression.*)) orelse return null;
            const pointer = try ctx.arena.create(expr.Expr);
            pointer.* = inner;

            return .{ .negate = pointer };
        },
        else => return null,
    }
}

fn numericTerm(ctx: *Compiler, expression: ast.Expression) Error!?expr.Term {
    switch (expression) {
        .number => |n| return .{ .number = n.value },
        .call => |call| {
            const measure = expr.Measure.fromString(call.name) orelse {
                if (deferred_calls.has(call.name)) return null;

                ctx.fail("unknown measure");

                return error.UnknownMeasure;
            };
            if (call.args.len != 1 or call.args[0] != .capture) {
                return ScalarAdapter.failWith(ctx, "measures expect one capture argument", call.range);
            }

            return .{ .measure = .{
                .measure = measure,
                .capture_id = try resolveCapture(ctx, call.args[0].capture.name),
            } };
        },
        else => return null,
    }
}

fn compareOp(op: ast.CompareOp) expr.Compare {
    return switch (op) {
        .eq => .eq,
        .ne => .ne,
        .gt => .gt,
        .ge => .ge,
        .lt => .lt,
        .le => .le,
    };
}

fn resolveCapture(ctx: *Compiler, name: []const u8) Error!query.CaptureId {
    for (ctx.captures, 0..) |existing, i| {
        if (std.mem.eql(u8, existing, name)) return @intCast(i);
    }

    ctx.fail("unknown capture");

    return error.UnknownCapture;
}

fn compileMessage(ctx: *Compiler, message: []const u8) Error!rule.Message {
    const raw = bytes.scanMessage(ctx.arena, message) catch return failPlaceholder(ctx);
    const tokens = raw orelse return .{ .plain = try ctx.arena.dupe(u8, message) };

    if (tokens.len == 1 and tokens[0] == .literal) return .{ .plain = tokens[0].literal };

    const segments = try ctx.arena.alloc(rule.MessageSegment, tokens.len);
    for (tokens, segments) |tok, *seg| {
        seg.* = switch (tok) {
            .literal => |s| .{ .literal = s },
            .placeholder => |inner| .{ .placeholder = try parsePlaceholder(ctx, inner) },
        };
    }

    return .{ .segments = segments };
}

fn compileFix(ctx: *Compiler, r: ast.Rule) Error!?rule.Fix {
    const fix = r.emit.fix orelse return null;

    return .{
        .safety = switch (fix.safety) {
            .safe => .safe,
            .unsafe => .unsafe,
        },
        .target_id = try fixTargetId(ctx, r, fix.target),
        .template = try compileFixTemplate(ctx, r, fix.template),
    };
}

fn compileSuggestions(ctx: *Compiler, r: ast.Rule) Error![]const rule.Suggestion {
    if (r.emit.suggestions.len == 0) return &.{};

    const suggestions = try ctx.arena.alloc(rule.Suggestion, r.emit.suggestions.len);
    for (r.emit.suggestions, suggestions) |s, *out| {
        out.* = .{
            .label = try ctx.arena.dupe(u8, s.label),
            .target_id = try fixTargetId(ctx, r, s.target),
            .template = try compileFixTemplate(ctx, r, s.template),
        };
    }

    return suggestions;
}

fn fixTargetId(ctx: *Compiler, r: ast.Rule, target: ?ast.Capture) Error!query.CaptureId {
    const name = if (target) |t| t.name else r.emit.capture.name;
    const pattern = r.match.?.node;
    if (!captureExists(pattern, name)) {
        ctx.fail("fix capture not found in match");

        return error.UnknownCapture;
    }

    if (!guaranteedCapture(pattern, name)) {
        ctx.fail("fix capture must be bound in every alternation branch");

        return error.FixCaptureMissingInBranch;
    }

    return resolveCapture(ctx, name);
}

fn compileFixTemplate(ctx: *Compiler, r: ast.Rule, template: []const u8) Error!rule.Message {
    const message = try compileMessage(ctx, template);
    if (message != .segments) return message;

    const pattern = r.match.?.node;
    for (message.segments) |segment| {
        if (segment != .placeholder) continue;
        const name = ctx.captures[segment.placeholder.capture_id];
        if (guaranteedCapture(pattern, name)) continue;
        ctx.fail("fix capture must be bound in every alternation branch");

        return error.FixCaptureMissingInBranch;
    }

    return message;
}

fn parsePlaceholder(ctx: *Compiler, inner: []const u8) Error!rule.Placeholder {
    const open = std.mem.indexOfScalar(u8, inner, '(') orelse return failPlaceholder(ctx);
    if (inner.len == 0 or inner[inner.len - 1] != ')') return failPlaceholder(ctx);

    const name = inner[0..open];
    const arg = inner[open + 1 .. inner.len - 1];

    if (arg.len < 2 or arg[0] != '@') return failPlaceholder(ctx);

    const measure = expr.Measure.fromString(name) orelse return failPlaceholder(ctx);

    return .{ .measure = measure, .capture_id = try resolveCapture(ctx, arg[1..]) };
}

fn failPlaceholder(ctx: *Compiler) Error {
    ctx.fail("message placeholder must be {<measure>(@capture)}");
    return error.UnsupportedPlaceholder;
}

test "compile: translates string predicates" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule strict-logging {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @receiver
        \\      property: property_identifier @method
        \\    }
        \\  }
        \\  where {
        \\    text(@receiver) != "logger"
        \\    matches(text(@method), "^log")
        \\    !matches(text(@method), "^debug")
        \\  }
        \\  emit @match { message "bad logging call" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 3), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_eq, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(rule.PredicateOp.match, std.meta.activeTag(predicates[1]));
    try std.testing.expectEqual(rule.PredicateOp.not_match, std.meta.activeTag(predicates[2]));
    try std.testing.expectEqualStrings("logger", predicates[0].not_eq[1].string);
}

test "compile: translates numeric measures to where expressions" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule max-complexity {
        \\  lang ts
        \\  match function_declaration @match
        \\  where { complexity(@match) > 10 || nesting(@match) > 3 }
        \\  emit @match { message "too complex" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.where, std.meta.activeTag(predicates[0]));
    const where_expr = predicates[0].where;
    try std.testing.expectEqual(@as(usize, 2), where_expr.any.len);
    try std.testing.expectEqual(@as(u32, 10), where_expr.any[0].compare.right.number);
    try std.testing.expectEqual(@as(u32, 3), where_expr.any[1].compare.right.number);
    try std.testing.expect(compiled.needs_measures);
}

test "compile: text compared with a number is a numeric measure" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule short-timeouts {
        \\  lang ts
        \\  match variable_declarator @match {
        \\    value: number @n
        \\  }
        \\  where { text(@n) > 30000 }
        \\  emit @match { message "too long" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.where, std.meta.activeTag(predicates[0]));
    const where_expr = predicates[0].where;
    try std.testing.expectEqual(expr.Measure.text, where_expr.compare.left.measure.measure);
    try std.testing.expectEqual(@as(u32, 30000), where_expr.compare.right.number);
    try std.testing.expect(compiled.needs_measures);
}

test "compile: rejects a half-string comparison without numeric interpretation" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match
        \\  where { complexity(@match) > "high" }
        \\  emit @match { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};

    try std.testing.expectError(error.UnsupportedPredicate, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqual(language.Name.ts, diag.lang.?);
    try std.testing.expectEqualStrings("bad", diag.rule_id);
    try std.testing.expectEqualStrings("unsupported where expression", diag.detail);
}

test "compile: builds message segments from call placeholders" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule max-complexity {
        \\  lang ts
        \\  match function_declaration @match
        \\  where { complexity(@match) > 10 }
        \\  emit @match { message "complexity {complexity(@match)} exceeds 10" }
        \\}
    );
    defer compiled.deinit();

    const segments = compiled.patterns[0].meta.message.?.segments;
    try std.testing.expectEqual(@as(usize, 3), segments.len);
    try std.testing.expectEqualStrings("complexity ", segments[0].literal);
    try std.testing.expectEqual(.complexity, segments[1].placeholder.measure);
    try std.testing.expectEqualStrings(" exceeds 10", segments[2].literal);
}

test "compile: rejects invalid negated field names" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match function_declaration @match { !not_a_field }
        \\  emit @match { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.QueryCompileFailed, compile(gpa, .go, file, &diag));
    try std.testing.expectEqualStrings("bad", diag.rule_id);
    try std.testing.expectEqualStrings("node kind or field is invalid for the grammar", diag.detail);
}

test "compile: rejects negated fields on anonymous tokens" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match binary_expression @match {
        \\    operator: "&&" { !left }
        \\  }
        \\  emit @match { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnsupportedMatch, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("anonymous tokens cannot have child patterns", diag.detail);
}

test "compile: rejects an emit capture missing from an alternation branch" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match parameter_declaration {
        \\    type: [type_identifier @match, pointer_type { child: type_identifier }]
        \\  }
        \\  emit @match { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.EmitCaptureMissingInBranch, compile(gpa, .go, file, &diag));
    try std.testing.expectEqualStrings("bad", diag.rule_id);
    try std.testing.expectEqualStrings("emit capture must be bound in every alternation branch", diag.detail);
}

test "compile: nested matchers accept alternations with fields" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule has-function {
        \\  lang go
        \\  match source_file @match
        \\  where {
        \\    has @match [function_declaration, func_literal] {
        \\      body: block @body
        \\    }
        \\  }
        \\  emit @match { message "has a function" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.has, std.meta.activeTag(predicates[0]));
    const nested = predicates[0].has.matcher;
    try std.testing.expect(nested.root_capture_id < nested.capture_count);
}

test "compile: any groups lower to any_group predicates" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule contextual-panic {
        \\  lang go
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    text(@fn) == "panic"
        \\    any {
        \\      inside @match if_statement
        \\      inside @match for_statement
        \\    }
        \\  }
        \\  emit @match { message "contextual panic" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 2), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.eq, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(rule.PredicateOp.any_group, std.meta.activeTag(predicates[1]));
    const members = predicates[1].any_group;
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqual(rule.PredicateOp.inside, std.meta.activeTag(members[0]));
    try std.testing.expectEqual(rule.PredicateOp.inside, std.meta.activeTag(members[1]));
}

test "compile: conjunction members stay atomic inside any groups" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule paired-names {
        \\  lang go
        \\  match binary_expression @match {
        \\    left: identifier @left
        \\    right: identifier @right
        \\  }
        \\  where {
        \\    any {
        \\      text(@left) == "a" && text(@right) == "b"
        \\      text(@left) == "c"
        \\    }
        \\  }
        \\  emit @match { message "paired names" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.any_group, std.meta.activeTag(predicates[0]));
    const members = predicates[0].any_group;
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqual(rule.PredicateOp.all_group, std.meta.activeTag(members[0]));
    try std.testing.expectEqual(@as(usize, 2), members[0].all_group.len);
    try std.testing.expectEqual(rule.PredicateOp.eq, std.meta.activeTag(members[1]));
}

test "compile: measures inside groups set needs_measures" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule complex-or-named {
        \\  lang go
        \\  match function_declaration @match {
        \\    name: identifier @name
        \\  }
        \\  where {
        \\    any {
        \\      complexity(@match) > 5
        \\      text(@name) == "legacy"
        \\    }
        \\  }
        \\  emit @match { message "complex or named" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(true, compiled.needs_measures);
}

test "compile: skips project rules and other languages" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule go-only {
        \\  lang go
        \\  match call_expression @match
        \\  emit @match { message "go" }
        \\}
        \\rule project-wide {
        \\  kind project
        \\  where { text(@import) == "x" }
        \\  emit @import { message "project" }
        \\}
        \\rule ts-only {
        \\  lang ts
        \\  match call_expression @match
        \\  emit @match { message "ts" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(@as(usize, 1), compiled.patterns.len);
    try std.testing.expectEqualStrings("ts-only", compiled.patterns[0].meta.rule_id);
}

test "compile: rejects invalid rules" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const cases = [_]struct { err: anyerror, source: []const u8 }{
        .{ .err = error.UnknownLanguage, .source =
        \\rule bad {
        \\  lang python
        \\  match call_expression @match
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.UnsupportedMatch, .source =
        \\rule bad {
        \\  lang ts
        \\  match kind function @match
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.UnknownCapture, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match
        \\  emit @nope { message "bad" }
        \\}
        },
        .{ .err = error.EmitCaptureConflict, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  emit @name { message "bad" }
        \\}
        },
        .{ .err = error.UnknownCapture, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match
        \\  where { text(@ghost) == "x" }
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.InvalidStringComparison, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where { text(@fn) > "a" }
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.UnknownMeasure, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match
        \\  where { junk(@match) > 3 }
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.UnsupportedPredicate, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @a
        \\      property: property_identifier @b
        \\    }
        \\  }
        \\  where { text(@a) == "x" || text(@b) == "y" }
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.QueryCompileFailed, .source =
        \\rule bad {
        \\  lang ts
        \\  match not_a_real_node_kind @match
        \\  emit @match { message "bad" }
        \\}
        },
        .{ .err = error.UnsupportedPlaceholder, .source =
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match
        \\  emit @match { message "value {junk(@match)}" }
        \\}
        },
    };

    for (cases) |case| {
        try std.testing.expectError(case.err, compileLocal(gpa, arena.allocator(), .ts, case.source));
    }
}

test "compile: folds string disjunctions into any-of" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule no-weak-assertions {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      property: property_identifier @name
        \\    }
        \\  }
        \\  where {
        \\    text(@name) == "toBeDefined" || text(@name) == "toBeNull" || text(@name) == "toBeTruthy"
        \\  }
        \\  emit @match { message "weak assertion" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.any_of, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(@as(usize, 4), predicates[0].any_of.len);
    try std.testing.expectEqualStrings("toBeDefined", predicates[0].any_of[1].string);
    try std.testing.expectEqualStrings("toBeNull", predicates[0].any_of[2].string);
    try std.testing.expectEqualStrings("toBeTruthy", predicates[0].any_of[3].string);
}

test "compile: negated string disjunction becomes not-any-of" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule allowlist {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    !(text(@name) == "info" || text(@name) == "warn")
        \\  }
        \\  emit @match { message "not allowlisted" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_any_of, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(@as(usize, 3), predicates[0].not_any_of.len);
}

test "compile: anyOf helper lowers to the any-of predicate" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule no-weak-assertions {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      property: property_identifier @name
        \\    }
        \\  }
        \\  where {
        \\    anyOf(text(@name), "toBeDefined", "toBeNull", "toBeTruthy")
        \\  }
        \\  emit @match { message "weak assertion" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.any_of, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(@as(usize, 4), predicates[0].any_of.len);
    try std.testing.expectEqualStrings("toBeDefined", predicates[0].any_of[1].string);
    try std.testing.expectEqualStrings("toBeNull", predicates[0].any_of[2].string);
    try std.testing.expectEqualStrings("toBeTruthy", predicates[0].any_of[3].string);
}

test "compile: noneOf helper lowers to the not-any-of predicate" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule allowlist {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    noneOf(text(@name), "info", "warn")
        \\  }
        \\  emit @match { message "not allowlisted" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_any_of, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(@as(usize, 3), predicates[0].not_any_of.len);
}

test "compile: in operator lowers to the any-of predicate" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule no-weak-assertions {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      property: property_identifier @name
        \\    }
        \\  }
        \\  where {
        \\    text(@name) in ["toBeDefined", "toBeNull", "toBeTruthy"]
        \\  }
        \\  emit @match { message "weak assertion" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.any_of, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(@as(usize, 4), predicates[0].any_of.len);
    try std.testing.expectEqualStrings("toBeDefined", predicates[0].any_of[1].string);
    try std.testing.expectEqualStrings("toBeNull", predicates[0].any_of[2].string);
    try std.testing.expectEqualStrings("toBeTruthy", predicates[0].any_of[3].string);
}

test "compile: not in operator lowers to the not-any-of predicate" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule allowlist {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    text(@name) not in ["info", "warn"]
        \\  }
        \\  emit @match { message "not allowlisted" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_any_of, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(@as(usize, 3), predicates[0].not_any_of.len);
}

test "compile: negated in operator lowers to not-any-of" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule allowlist {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    !(text(@name) in ["info", "warn"])
        \\  }
        \\  emit @match { message "not allowlisted" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(rule.PredicateOp.not_any_of, std.meta.activeTag(predicates[0]));
}

test "compile: anyOf without any values is rejected" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const got = compileLocal(gpa, arena.allocator(), .ts,
        \\rule bad {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @name
        \\  }
        \\  where {
        \\    anyOf(text(@name))
        \\  }
        \\  emit @match { message "bad" }
        \\}
    );
    try std.testing.expectError(error.UnsupportedPredicate, got);
}

test "compile: disjunction across different captures is unsupported" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const got = compileLocal(gpa, arena.allocator(), .ts,
        \\rule mixed {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @obj
        \\      property: property_identifier @name
        \\    }
        \\  }
        \\  where {
        \\    text(@obj) == "console" || text(@name) == "log"
        \\  }
        \\  emit @match { message "mixed" }
        \\}
    );

    try std.testing.expectError(error.UnsupportedPredicate, got);
}

test "compile: translates has composition to a nested matcher" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule has-panic {
        \\  lang go
        \\  match function_declaration @match
        \\  where {
        \\    has @match call_expression {
        \\      function: identifier @fn
        \\      where {
        \\        text(@fn) == "panic"
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "function panics" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.has, std.meta.activeTag(predicates[0]));
    const nested = predicates[0].has.matcher;
    try std.testing.expect(nested.root_capture_id < nested.capture_count);
    try std.testing.expectEqual(@as(usize, 1), nested.predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.eq, std.meta.activeTag(nested.predicates[0]));
    try std.testing.expectEqualStrings("panic", nested.predicates[0].eq[1].string);
    try std.testing.expect(!compiled.needs_measures);
}

test "compile: reuses a bound nested root capture" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule outside-logger {
        \\  lang ts
        \\  match call_expression @match
        \\  where {
        \\    not inside @match class_declaration @cls {
        \\      name: type_identifier @name
        \\      where {
        \\        text(@name) == "Logger"
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "only inside Logger" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(rule.PredicateOp.not_inside, std.meta.activeTag(predicates[0]));
    const nested = predicates[0].not_inside.matcher;
    try std.testing.expectEqual(nested.pattern.capture.?, nested.root_capture_id);
}

test "compile: translates not parent composition to a nested matcher" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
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
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_parent, std.meta.activeTag(predicates[0]));
    const nested = predicates[0].not_parent.matcher;
    try std.testing.expect(nested.root_capture_id < nested.capture_count);
    try std.testing.expect(!compiled.needs_measures);
}

test "compile: translates count with a comparison" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule too-many-returns {
        \\  lang ts
        \\  match function_declaration @match
        \\  where {
        \\    count @match return_statement > 3
        \\  }
        \\  emit @match { message "too many returns" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(rule.PredicateOp.count, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(expr.Compare.gt, predicates[0].count.compare.op);
    try std.testing.expectEqual(@as(u32, 3), predicates[0].count.compare.value);
}

test "compile: unknown subject capture in composition fails" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    has @nope return_statement
        \\  }
        \\  emit @id { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnknownCapture, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("bad", diag.rule_id);
    try std.testing.expectEqualStrings("unknown capture", diag.detail);
}

test "compile: invalid node kind in a nested matcher fails" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    has @id not_a_real_node_kind
        \\  }
        \\  emit @id { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.QueryCompileFailed, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("bad", diag.rule_id);
    try std.testing.expectEqualStrings("node kind or field is invalid for the grammar", diag.detail);
}

test "compile: reserved nested root capture fails" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where {
        \\    has @id return_statement @kata-nested-root
        \\  }
        \\  emit @id { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.ReservedCapture, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("kata-nested-root is a reserved capture", diag.detail);
}

test "compile: measures in a nested where set needs_measures" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule complex-methods {
        \\  lang ts
        \\  match class_declaration @match
        \\  where {
        \\    has @match method_definition @method {
        \\      where {
        \\        complexity(@method) > 5
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "class has a complex method" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expect(compiled.needs_measures);
}

test "compile: translates string helper predicates" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule hook-names {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    startsWith(text(@fn), "use")
        \\    !endsWith(text(@fn), "Deprecated")
        \\    contains(text(@fn), "Effect")
        \\    !contains(text(@fn), "Legacy")
        \\  }
        \\  emit @match { message "bad hook name" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 4), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.starts_with, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(rule.PredicateOp.not_ends_with, std.meta.activeTag(predicates[1]));
    try std.testing.expectEqual(rule.PredicateOp.contains, std.meta.activeTag(predicates[2]));
    try std.testing.expectEqual(rule.PredicateOp.not_contains, std.meta.activeTag(predicates[3]));
    try std.testing.expectEqualStrings("use", predicates[0].starts_with[1].string);
    try std.testing.expectEqualStrings("Deprecated", predicates[1].not_ends_with[1].string);
    try std.testing.expectEqualStrings("Effect", predicates[2].contains[1].string);
    try std.testing.expectEqualStrings("Legacy", predicates[3].not_contains[1].string);
}

test "compile: string helpers require two text arguments" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { startsWith(text(@id)) }
        \\  emit @id { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnsupportedPredicate, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("startsWith, endsWith, and contains expect (value, text)", diag.detail);
}

test "compile: translates glob predicates" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule no-internal-imports {
        \\  lang ts
        \\  match import_statement @match {
        \\    source: string {
        \\      child: string_fragment @src
        \\    }
        \\  }
        \\  where {
        \\    glob(text(@src), "**/internal/**")
        \\    !glob(text(@src), "**/public/**")
        \\  }
        \\  emit @match { message "internal import" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 2), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.glob, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(rule.PredicateOp.not_glob, std.meta.activeTag(predicates[1]));
    try std.testing.expectEqualStrings("**/internal/**", predicates[0].glob[1].string);
    try std.testing.expectEqualStrings("**/public/**", predicates[1].not_glob[1].string);
}

test "compile: glob requires a string literal pattern" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { glob(text(@id), text(@id)) }
        \\  emit @id { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnsupportedPredicate, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("glob expects (value, \"pattern\")", diag.detail);
}

test "compile: translates capture presence predicates" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule has-returns {
        \\  lang ts
        \\  match function_declaration @match {
        \\    body: statement_block {
        \\      children: return_statement @rets
        \\    }
        \\  }
        \\  where {
        \\    capture(@rets)
        \\    !capture(@rets)
        \\  }
        \\  emit @match { message "impossible" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 2), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.captured, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(rule.PredicateOp.not_captured, std.meta.activeTag(predicates[1]));
}

test "compile: capture predicate requires one capture argument" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @id
        \\  where { capture("id") }
        \\  emit @id { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnsupportedPredicate, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("capture expects one capture argument", diag.detail);
}

test "compile: builds a fix with the default target" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule prefer-number-parseint {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match {
        \\    message "Prefer Number.parseInt"
        \\    fix safe "Number.parseInt"
        \\  }
        \\}
    );
    defer compiled.deinit();

    const fix = compiled.patterns[0].meta.fix.?;
    try std.testing.expectEqual(diagnostic.Safety.safe, fix.safety);
    try std.testing.expectEqual(compiled.patterns[0].match_capture_id.?, fix.target_id);
    try std.testing.expectEqualStrings("Number.parseInt", fix.template.plain);
    try std.testing.expectEqual(@as(usize, 0), compiled.patterns[0].meta.suggestions.len);
}

test "compile: builds an unsafe fix targeting another capture with segments" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule wrap-call {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  emit @match {
        \\    message "wrap it"
        \\    fix unsafe @fn "wrap({text(@fn)})"
        \\  }
        \\}
    );
    defer compiled.deinit();

    const fix = compiled.patterns[0].meta.fix.?;
    try std.testing.expectEqual(diagnostic.Safety.unsafe, fix.safety);
    try std.testing.expect(fix.target_id != compiled.patterns[0].match_capture_id.?);
    const segments = fix.template.segments;
    try std.testing.expectEqual(@as(usize, 3), segments.len);
    try std.testing.expectEqualStrings("wrap(", segments[0].literal);
    try std.testing.expectEqual(expr.Measure.text, segments[1].placeholder.measure);
    try std.testing.expectEqualStrings(")", segments[2].literal);
    try std.testing.expectEqual(true, compiled.needs_measures);
}

test "compile: builds suggestions in order" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule no-any {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match {
        \\    message "no any"
        \\    suggest "use unknown" "unknown"
        \\    suggest "delete it" ""
        \\  }
        \\}
    );
    defer compiled.deinit();

    const suggestions = compiled.patterns[0].meta.suggestions;
    try std.testing.expectEqual(@as(usize, 2), suggestions.len);
    try std.testing.expectEqualStrings("use unknown", suggestions[0].label);
    try std.testing.expectEqualStrings("unknown", suggestions[0].template.plain);
    try std.testing.expectEqual(compiled.patterns[0].match_capture_id.?, suggestions[0].target_id);
    try std.testing.expectEqualStrings("delete it", suggestions[1].label);
    try std.testing.expectEqualStrings("", suggestions[1].template.plain);
    try std.testing.expectEqual(false, compiled.patterns[0].meta.fix != null);
}

test "compile: rejects a fix target missing from an alternation branch" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match parameter_declaration @match {
        \\    type: [type_identifier @t, pointer_type { child: type_identifier }]
        \\  }
        \\  emit @match {
        \\    message "bad"
        \\    fix safe @t "x"
        \\  }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.FixCaptureMissingInBranch, compile(gpa, .go, file, &diag));
    try std.testing.expectEqualStrings("fix capture must be bound in every alternation branch", diag.detail);
}

test "compile: rejects a fix template capture missing from an alternation branch" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match parameter_declaration @match {
        \\    type: [type_identifier @t, pointer_type { child: type_identifier }]
        \\  }
        \\  emit @match {
        \\    message "bad"
        \\    suggest "swap" "{text(@t)}"
        \\  }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.FixCaptureMissingInBranch, compile(gpa, .go, file, &diag));
    try std.testing.expectEqualStrings("fix capture must be bound in every alternation branch", diag.detail);
}

test "compile: rejects an unknown fix target" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match {
        \\    message "bad"
        \\    fix safe @ghost "x"
        \\  }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnknownCapture, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("fix capture not found in match", diag.detail);
}

test "compile: needs measures when only the fix template interpolates" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule echo {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match {
        \\    message "plain"
        \\    fix safe "{text(@match)}"
        \\  }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(true, compiled.needs_measures);
}

test "compile: translates follows and precedes to nested matchers" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule sequenced {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    not follows @match expression_statement
        \\    precedes @match return_statement
        \\  }
        \\  emit @match { message "sequenced" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 2), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_follows, std.meta.activeTag(predicates[0]));
    try std.testing.expectEqual(rule.PredicateOp.precedes, std.meta.activeTag(predicates[1]));

    const follows = predicates[0].not_follows;
    try std.testing.expectEqual(@as(usize, 1), follows.args.len);
    try std.testing.expectEqual(compiled.patterns[0].match_capture_id.?, follows.args[0].capture);
    try std.testing.expect(follows.matcher.root_capture_id < follows.matcher.capture_count);
    try std.testing.expectEqual(@as(usize, 0), follows.until_kinds.len);
    try std.testing.expect(!compiled.needs_measures);
}

test "compile: rejects follows with an unknown subject capture" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    follows @nope expression_statement
        \\  }
        \\  emit @match { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnknownCapture, compile(gpa, .go, file, &diag));
    try std.testing.expectEqualStrings("unknown capture", diag.detail);
}

test "compile: measures in a follows nested where set needs_measures" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .go,
        \\rule long-neighbour {
        \\  lang go
        \\  match expression_statement @match
        \\  where {
        \\    follows @match func_literal @fn {
        \\      where {
        \\        length(@fn) > 3
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "long neighbour" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(rule.PredicateOp.follows, std.meta.activeTag(compiled.patterns[0].meta.predicates[0]));
    try std.testing.expectEqual(true, compiled.needs_measures);
}

test "compile: translates between with both subject captures" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule bracketed {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\    child: expression_statement @commit
        \\  }
        \\  where {
        \\    not between @begin @commit return_statement
        \\  }
        \\  emit @block { message "bracketed" }
        \\}
    );
    defer compiled.deinit();

    const predicates = compiled.patterns[0].meta.predicates;
    try std.testing.expectEqual(@as(usize, 1), predicates.len);
    try std.testing.expectEqual(rule.PredicateOp.not_between, std.meta.activeTag(predicates[0]));

    const between = predicates[0].not_between;
    try std.testing.expectEqual(@as(usize, 2), between.args.len);
    try std.testing.expect(between.args[0].capture != between.args[1].capture);
    try std.testing.expect(between.matcher.root_capture_id < between.matcher.capture_count);
    try std.testing.expect(!compiled.needs_measures);
}

test "compile: rejects between with an unknown second capture" {
    const parseRuleFile = @import("dsl-test").utils.parseRuleFile;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const file = try parseRuleFile(arena.allocator(),
        \\rule bad {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\  }
        \\  where {
        \\    between @begin @nope return_statement
        \\  }
        \\  emit @block { message "bad" }
        \\}
    );
    var diag: rule.Diagnostic = .{};
    try std.testing.expectError(error.UnknownCapture, compile(gpa, .ts, file, &diag));
    try std.testing.expectEqualStrings("unknown capture", diag.detail);
}

test "compile: measures in a between nested where set needs_measures" {
    const compileLocal = @import("dsl-test").utils.compileLocal;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try compileLocal(gpa, arena.allocator(), .ts,
        \\rule long-interval {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin
        \\    child: expression_statement @commit
        \\  }
        \\  where {
        \\    between @begin @commit expression_statement @mid {
        \\      where {
        \\        length(@mid) > 3
        \\      }
        \\    }
        \\  }
        \\  emit @block { message "long interval" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(rule.PredicateOp.between, std.meta.activeTag(compiled.patterns[0].meta.predicates[0]));
    try std.testing.expectEqual(true, compiled.needs_measures);
}
