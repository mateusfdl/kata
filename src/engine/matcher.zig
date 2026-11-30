const std = @import("std");

const expr = @import("expr.zig");
const family_mod = @import("family/family.zig");
const glob = @import("glob.zig");
const interval = @import("shared").interval;
const MatchWorkspace = @import("match_workspace.zig").MatchWorkspace;
const metric = @import("metric.zig");
const MetricCache = @import("metric_cache.zig").MetricCache;
const query = @import("query.zig");
const rule = @import("rule.zig");
const Node = @import("node.zig").Node;

const ByteInterval = interval.Type(u32, .half_open);

pub const MetricContext = struct {
    allocator: std.mem.Allocator,
    compiled: *const metric.Compiled,
    fam: family_mod.Family,
    cache: ?*MetricCache = null,
};

pub const EvalContext = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    root: Node,
    metric: ?MetricContext = null,
};

const CountingSink = struct {
    matcher: *const rule.NestedMatcher,
    subject: Node,
    ctx: EvalContext,
    total: u32 = 0,

    pub fn emit(self: *CountingSink, bindings: []const ?Node) std.mem.Allocator.Error!query.ScanControl {
        if (try nestedMatchPasses(self.matcher, .{ .nodes = bindings }, self.subject, self.ctx)) self.total += 1;
        return .continue_scan;
    }
};

const NodeMeasures = struct {
    ctx: MetricContext,
    match: query.Match,
    source: []const u8,

    pub const Error = std.mem.Allocator.Error;

    pub fn measure(self: NodeMeasures, m: expr.Measure, capture_id: query.CaptureId) Error!?u32 {
        const node = self.match.get(capture_id) orelse return null;

        return switch (m) {
            .complexity, .nesting => try self.expensiveMeasure(m, node),
            .length => metric.lengthOf(node),
            .text => self.numericText(node),
            .params => metric.paramsOf(node, self.ctx.fam),
            .args => metric.argsOf(node, self.ctx.fam),
            .position => metric.positionOf(node),
            .siblings => metric.siblingsOf(node),
        };
    }

    fn expensiveMeasure(self: NodeMeasures, kind: expr.Measure, node: Node) Error!u32 {
        if (self.ctx.cache) |cache| {
            return switch (kind) {
                .complexity => try cache.complexity(self.ctx.allocator, self.ctx.compiled, node),
                .nesting => try cache.nesting(self.ctx.allocator, self.ctx.compiled, node),
                else => unreachable,
            };
        }

        var analysis = try metric.analyze(self.ctx.allocator, self.ctx.compiled, node);
        defer analysis.deinit();
        const measures = try analysis.measures();

        return switch (kind) {
            .complexity => measures.complexity,
            .nesting => measures.nesting,
            else => unreachable,
        };
    }

    fn numericText(self: NodeMeasures, node: Node) ?u32 {
        const text = node.text(self.source) orelse return null;

        return std.fmt.parseInt(u32, text, 10) catch null;
    }
};

const StringHelper = enum { starts_with, ends_with, contains, glob };

pub fn evaluate(
    predicates: []const rule.Predicate,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    for (predicates) |pred| {
        if (!try evalOne(pred, match, ctx)) return false;
    }
    return true;
}

fn evalOne(
    pred: rule.Predicate,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    return switch (pred) {
        .eq => |args| evalEq(args, match, ctx.source, false),
        .not_eq => |args| evalEq(args, match, ctx.source, true),
        .any_of => |args| evalAnyOf(args, match, ctx.source, false),
        .not_any_of => |args| evalAnyOf(args, match, ctx.source, true),
        .match => |p| evalMatch(p, match, ctx.source, false),
        .not_match => |p| evalMatch(p, match, ctx.source, true),
        .starts_with => |args| evalStringHelper(args, match, ctx.source, .starts_with, false),
        .not_starts_with => |args| evalStringHelper(args, match, ctx.source, .starts_with, true),
        .ends_with => |args| evalStringHelper(args, match, ctx.source, .ends_with, false),
        .not_ends_with => |args| evalStringHelper(args, match, ctx.source, .ends_with, true),
        .contains => |args| evalStringHelper(args, match, ctx.source, .contains, false),
        .not_contains => |args| evalStringHelper(args, match, ctx.source, .contains, true),
        .glob => |args| evalStringHelper(args, match, ctx.source, .glob, false),
        .not_glob => |args| evalStringHelper(args, match, ctx.source, .glob, true),
        .captured => |args| evalCaptured(args, match, false),
        .not_captured => |args| evalCaptured(args, match, true),
        .where => |where| evalWhere(where, match, ctx),
        .has => |p| evalHas(p, match, ctx, false),
        .not_has => |p| evalHas(p, match, ctx, true),
        .inside => |p| evalInside(p, match, ctx, false),
        .not_inside => |p| evalInside(p, match, ctx, true),
        .parent => |p| evalParent(p, match, ctx, false),
        .not_parent => |p| evalParent(p, match, ctx, true),
        .follows => |p| evalSequence(p, match, ctx, .follows, false),
        .not_follows => |p| evalSequence(p, match, ctx, .follows, true),
        .precedes => |p| evalSequence(p, match, ctx, .precedes, false),
        .not_precedes => |p| evalSequence(p, match, ctx, .precedes, true),
        .between => |p| evalBetween(p, match, ctx, false),
        .not_between => |p| evalBetween(p, match, ctx, true),
        .count => |p| evalCount(p, match, ctx),
        .any_group => |members| evalAnyGroup(members, match, ctx),
        .all_group => |members| evaluate(members, match, ctx),
    };
}

fn evalAnyGroup(
    members: []const rule.Predicate,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    for (members) |member| {
        if (try evalOne(member, match, ctx)) return true;
    }

    return false;
}

fn evalWhere(
    parsed: *const expr.Expr,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    const metric_ctx = ctx.metric orelse return false;
    const measures: NodeMeasures = .{ .ctx = metric_ctx, .match = match, .source = ctx.source };

    return expr.evaluate(parsed, measures);
}

fn evalHas(
    pred: rule.NestedPredicate,
    match: query.Match,
    ctx: EvalContext,
    negate: bool,
) std.mem.Allocator.Error!bool {
    const subject = subjectNode(pred.args, match) orelse return false;

    var sink: ExistentialSink = .{ .matcher = pred.matcher, .subject = subject, .ctx = ctx };
    // A sink can run a nested predicate before this scan returns. Each active scan needs a separate workspace.
    var workspace = MatchWorkspace.init(ctx.allocator);
    defer workspace.deinit();
    try query.streamWithWorkspace(&workspace, &pred.matcher.pattern, pred.matcher.capture_count, ctx.source, subject, &sink);

    return sink.found != negate;
}

const ExistentialSink = struct {
    matcher: *const rule.NestedMatcher,
    subject: Node,
    ctx: EvalContext,
    found: bool = false,

    pub fn emit(self: *ExistentialSink, bindings: []const ?Node) std.mem.Allocator.Error!query.ScanControl {
        if (!try nestedMatchPasses(self.matcher, .{ .nodes = bindings }, self.subject, self.ctx)) return .continue_scan;
        self.found = true;
        return .stop;
    }
};

fn evalInside(
    pred: rule.NestedPredicate,
    match: query.Match,
    ctx: EvalContext,
    negate: bool,
) std.mem.Allocator.Error!bool {
    const subject = subjectNode(pred.args, match) orelse return false;
    var workspace = MatchWorkspace.init(ctx.allocator);
    defer workspace.deinit();
    var current = subject.parent();
    while (current) |candidate| : (current = candidate.parent()) {
        var sink: EnclosingSink = .{ .matcher = pred.matcher, .subject = subject, .ctx = ctx, .require_strict = true };
        try query.streamAtWithWorkspace(&workspace, &pred.matcher.pattern, pred.matcher.capture_count, ctx.source, candidate, &sink);
        if (sink.found) return !negate;
        if (std.mem.indexOfScalar(u16, pred.until_kinds, candidate.kindId()) != null) break;
    }

    return negate;
}

fn evalParent(
    pred: rule.NestedPredicate,
    match: query.Match,
    ctx: EvalContext,
    negate: bool,
) std.mem.Allocator.Error!bool {
    const subject = subjectNode(pred.args, match) orelse return false;
    const parent = subject.parent() orelse return negate;

    var sink: EnclosingSink = .{ .matcher = pred.matcher, .subject = subject, .ctx = ctx };
    var workspace = MatchWorkspace.init(ctx.allocator);
    defer workspace.deinit();
    try query.streamAtWithWorkspace(&workspace, &pred.matcher.pattern, pred.matcher.capture_count, ctx.source, parent, &sink);

    return sink.found != negate;
}

const EnclosingSink = struct {
    matcher: *const rule.NestedMatcher,
    subject: Node,
    ctx: EvalContext,
    require_strict: bool = false,
    found: bool = false,

    pub fn emit(self: *EnclosingSink, bindings: []const ?Node) std.mem.Allocator.Error!query.ScanControl {
        const nested_match: query.Match = .{ .nodes = bindings };
        const candidate = nested_match.get(self.matcher.root_capture_id) orelse return .continue_scan;
        if (self.require_strict and !strictlyContains(candidate, self.subject)) return .continue_scan;
        if (!try evaluate(self.matcher.predicates, nested_match, self.ctx)) return .continue_scan;

        self.found = true;
        return .stop;
    }
};

const Direction = enum { follows, precedes };

fn evalSequence(
    pred: rule.NestedPredicate,
    match: query.Match,
    ctx: EvalContext,
    direction: Direction,
    negate: bool,
) std.mem.Allocator.Error!bool {
    const subject = subjectNode(pred.args, match) orelse return false;
    const parent = subject.parent() orelse return negate;
    var workspace = MatchWorkspace.init(ctx.allocator);
    defer workspace.deinit();

    var siblings = parent.namedChildren();
    while (siblings.next()) |candidate| {
        if (!inDirection(direction, subject, candidate)) continue;
        if (sameRange(candidate, subject)) continue;
        if (try candidateMatches(&workspace, pred.matcher, candidate, ctx)) return !negate;
    }

    return negate;
}

const BoundPair = struct {
    left: Node,
    right: Node,
};

fn evalBetween(
    pred: rule.NestedPredicate,
    match: query.Match,
    ctx: EvalContext,
    negate: bool,
) std.mem.Allocator.Error!bool {
    const bounds = boundPair(pred.args, match) orelse return false;
    const parent = bounds.left.parent() orelse return false;
    const right_parent = bounds.right.parent() orelse return false;
    if (!parent.eql(right_parent)) return false;
    var workspace = MatchWorkspace.init(ctx.allocator);
    defer workspace.deinit();

    var siblings = parent.namedChildren();
    while (siblings.next()) |candidate| {
        if (bounds.left.endByte() > bounds.right.startByte()) return negate;
        const between = ByteInterval.init(bounds.left.endByte(), bounds.right.startByte());
        if (!between.containsInterval(nodeInterval(candidate))) continue;
        if (sameRange(candidate, bounds.left) or sameRange(candidate, bounds.right)) continue;
        if (try candidateMatches(&workspace, pred.matcher, candidate, ctx)) return !negate;
    }

    return negate;
}

fn boundPair(args: []const rule.PredicateOperand, match: query.Match) ?BoundPair {
    if (args.len != 2) return null;

    const first = captureNode(args[0], match) orelse return null;
    const second = captureNode(args[1], match) orelse return null;

    return if (first.startByte() <= second.startByte())
        .{ .left = first, .right = second }
    else
        .{ .left = second, .right = first };
}

fn captureNode(operand: rule.PredicateOperand, match: query.Match) ?Node {
    return switch (operand) {
        .capture => |id| match.get(id),
        .string => null,
    };
}

fn inDirection(direction: Direction, subject: Node, candidate: Node) bool {
    return switch (direction) {
        .follows => nodeInterval(subject).endsBefore(nodeInterval(candidate)),
        .precedes => nodeInterval(candidate).endsBefore(nodeInterval(subject)),
    };
}

fn candidateMatches(
    workspace: *MatchWorkspace,
    nested: *const rule.NestedMatcher,
    candidate: Node,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    var sink: EnclosingSink = .{ .matcher = nested, .subject = candidate, .ctx = ctx };
    try query.streamAtWithWorkspace(workspace, &nested.pattern, nested.capture_count, ctx.source, candidate, &sink);

    return sink.found;
}

fn evalCount(
    pred: rule.CountPredicate,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    const subject = subjectNode(pred.args, match) orelse return false;

    var sink: CountingSink = .{ .matcher = pred.matcher, .subject = subject, .ctx = ctx };
    var workspace = MatchWorkspace.init(ctx.allocator);
    defer workspace.deinit();
    try query.streamWithWorkspace(&workspace, &pred.matcher.pattern, pred.matcher.capture_count, ctx.source, subject, &sink);

    return compareCount(pred.compare.op, sink.total, pred.compare.value);
}

fn nestedMatchPasses(
    nested: *const rule.NestedMatcher,
    nested_match: query.Match,
    subject: Node,
    ctx: EvalContext,
) std.mem.Allocator.Error!bool {
    const root_node = nested_match.get(nested.root_capture_id) orelse return false;
    if (sameRange(root_node, subject)) return false;

    return evaluate(nested.predicates, nested_match, ctx);
}

fn subjectNode(args: []const rule.PredicateOperand, match: query.Match) ?Node {
    if (args.len != 1) return null;

    return switch (args[0]) {
        .capture => |id| match.get(id),
        .string => null,
    };
}

fn strictlyContains(enclosing: Node, node: Node) bool {
    return nodeInterval(enclosing).strictlyContains(nodeInterval(node));
}

fn sameRange(a: Node, b: Node) bool {
    return nodeInterval(a).eql(nodeInterval(b));
}

fn nodeInterval(node: Node) ByteInterval {
    return .init(node.startByte(), node.endByte());
}

fn compareCount(op: expr.Compare, left: u32, right: u32) bool {
    return switch (op) {
        .eq => left == right,
        .ne => left != right,
        .gt => left > right,
        .ge => left >= right,
        .lt => left < right,
        .le => left <= right,
    };
}

pub fn renderMessage(
    allocator: std.mem.Allocator,
    segments: []const rule.MessageSegment,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    for (segments) |segment| {
        switch (segment) {
            .literal => |text| try out.appendSlice(allocator, text),
            .placeholder => |p| try renderPlaceholder(allocator, &out, p, match, ctx),
        }
    }

    return out.toOwnedSlice(allocator);
}

fn renderPlaceholder(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    p: rule.Placeholder,
    match: query.Match,
    ctx: EvalContext,
) std.mem.Allocator.Error!void {
    if (p.measure == .text) {
        const text = captureText(p.capture_id, match, ctx.source) orelse "?";

        return out.appendSlice(allocator, text);
    }

    const metric_ctx = ctx.metric orelse return out.appendSlice(allocator, "?");
    const measures: NodeMeasures = .{ .ctx = metric_ctx, .match = match, .source = ctx.source };
    const value = (try measures.measure(p.measure, p.capture_id)) orelse return out.appendSlice(allocator, "?");
    var buf: [std.fmt.count("{d}", .{std.math.maxInt(u32)})]u8 = undefined;
    const rendered = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;

    try out.appendSlice(allocator, rendered);
}

fn evalEq(
    args: []const rule.PredicateOperand,
    match: query.Match,
    source: []const u8,
    negate: bool,
) bool {
    if (args.len != 2) return false;

    const left_text = resolveText(args[0], match, source) orelse return false;
    const right_text = resolveText(args[1], match, source) orelse return false;

    return std.mem.eql(u8, left_text, right_text) != negate;
}

fn evalAnyOf(
    args: []const rule.PredicateOperand,
    match: query.Match,
    source: []const u8,
    negate: bool,
) bool {
    if (args.len < 2) return false;

    const left_text = resolveText(args[0], match, source) orelse return false;

    for (args[1..]) |arg| {
        const candidate = resolveText(arg, match, source) orelse continue;
        if (std.mem.eql(u8, left_text, candidate)) return !negate;
    }

    return negate;
}

fn evalCaptured(args: []const rule.PredicateOperand, match: query.Match, negate: bool) bool {
    if (args.len != 1) return false;

    const present = switch (args[0]) {
        .capture => |id| match.get(id) != null,
        .string => false,
    };

    return present != negate;
}

fn evalStringHelper(
    args: []const rule.PredicateOperand,
    match: query.Match,
    source: []const u8,
    helper: StringHelper,
    negate: bool,
) bool {
    if (args.len != 2) return false;

    const subject = resolveText(args[0], match, source) orelse return false;
    const candidate = resolveText(args[1], match, source) orelse return false;

    const found = switch (helper) {
        .starts_with => std.mem.startsWith(u8, subject, candidate),
        .ends_with => std.mem.endsWith(u8, subject, candidate),
        .contains => std.mem.indexOf(u8, subject, candidate) != null,
        .glob => glob.match(candidate, subject),
    };

    return found != negate;
}

fn evalMatch(
    pred: rule.RegexPredicate,
    match: query.Match,
    source: []const u8,
    negate: bool,
) bool {
    if (pred.args.len == 0) return false;

    const text = resolveText(pred.args[0], match, source) orelse return false;

    return pred.regex.isMatch(text) != negate;
}

fn resolveText(
    operand: rule.PredicateOperand,
    match: query.Match,
    source: []const u8,
) ?[]const u8 {
    return switch (operand) {
        .string => |s| s,
        .capture => |id| captureText(id, match, source),
    };
}

fn captureText(
    id: query.CaptureId,
    match: query.Match,
    source: []const u8,
) ?[]const u8 {
    const node = match.get(id) orelse return null;

    return node.text(source);
}

test "matcher: eq matches capture text against an equal string" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "foo" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .eq = &args }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_eq = &args }, match));
}

test "matcher: eq rejects differing capture and string texts" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "bar" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .eq = &args }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_eq = &args }, match));
}

test "matcher: eq compares two captures by text" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const frag = fixtures.firstOfKind(t.root(), "string_fragment").?;
    const match: query.Match = .{ .nodes = &.{ ident, ident, frag } };

    var same = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .eq = &same }, match));

    var different = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 2 } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .eq = &different }, match));
}

test "matcher: eq compares two string operands" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{} };

    var equal = [_]rule.PredicateOperand{ .{ .string = "a" }, .{ .string = "a" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .eq = &equal }, match));

    var different = [_]rule.PredicateOperand{ .{ .string = "a" }, .{ .string = "b" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .eq = &different }, match));
}

test "matcher: eq is false for an unbound capture regardless of negation" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ ident, null } };

    var args = [_]rule.PredicateOperand{ .{ .capture = 1 }, .{ .string = "foo" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .eq = &args }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_eq = &args }, match));
}

test "matcher: anyOf finds the capture text in the candidate list" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "baz" }, .{ .string = "foo" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .any_of = &args }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_any_of = &args }, match));
}

test "matcher: anyOf misses when no candidate equals the capture text" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "baz" }, .{ .string = "qux" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .any_of = &args }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_any_of = &args }, match));
}

test "matcher: anyOf skips unresolvable candidates" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ ident, null } };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 }, .{ .string = "foo" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .any_of = &args }, match));
}

test "matcher: startsWith checks the capture text prefix" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "fo" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .starts_with = &hit }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_starts_with = &hit }, match));

    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "oo" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .starts_with = &miss }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_starts_with = &miss }, match));
}

test "matcher: endsWith checks the capture text suffix" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "oo" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .ends_with = &hit }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_ends_with = &hit }, match));

    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "fo" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .ends_with = &miss }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_ends_with = &miss }, match));
}

test "matcher: contains checks for a substring of the capture text" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "o" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .contains = &hit }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_contains = &hit }, match));

    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "z" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .contains = &miss }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_contains = &miss }, match));
}

test "matcher: glob matches the capture text against a wildcard pattern" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "f*" } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .glob = &hit }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_glob = &hit }, match));

    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "b*" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .glob = &miss }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_glob = &miss }, match));
}

test "matcher: startsWith is false for an unbound capture" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{null} };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "fo" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .starts_with = &args }, match));
}

test "matcher: regex match tests the capture text" {
    const fixtures = @import("engine-test").matcher;
    const mvzr = @import("mvzr");
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const hit: rule.RegexPredicate = .{ .args = &args, .regex = mvzr.compile("^fo").? };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .match = hit }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_match = hit }, match));

    const miss: rule.RegexPredicate = .{ .args = &args, .regex = mvzr.compile("^bar").? };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .match = miss }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_match = miss }, match));
}

test "matcher: captured reflects whether the capture slot is bound" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ ident, null } };

    var bound = [_]rule.PredicateOperand{.{ .capture = 0 }};
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .captured = &bound }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_captured = &bound }, match));

    var unbound = [_]rule.PredicateOperand{.{ .capture = 1 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .captured = &unbound }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_captured = &unbound }, match));
}

test "matcher: captured treats a string operand as absent" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{} };

    var args = [_]rule.PredicateOperand{.{ .string = "foo" }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .captured = &args }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_captured = &args }, match));
}

test "matcher: eq is false when the operand count is not two" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var one = [_]rule.PredicateOperand{.{ .capture = 0 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .eq = &one }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_eq = &one }, match));

    var three = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "foo" }, .{ .string = "foo" } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .eq = &three }, match));
}

test "matcher: anyOf is false with fewer than two operands" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .any_of = &args }, match));
}

test "matcher: contains is false when the operand count is not two" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .contains = &args }, match));
}

test "matcher: captured is false when the operand count is not one" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 0 } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .captured = &args }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_captured = &args }, match));
}

test "matcher: anyGroup passes when one member passes" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "baz" } };
    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "foo" } };
    var members = [_]rule.Predicate{ .{ .eq = &miss }, .{ .eq = &hit } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .any_group = &members }, match));
}

test "matcher: anyGroup fails when every member fails" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var first = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "baz" } };
    var second = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "qux" } };
    var members = [_]rule.Predicate{ .{ .eq = &first }, .{ .eq = &second } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .any_group = &members }, match));
}

test "matcher: empty anyGroup fails and empty allGroup passes" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{} };

    var none = [_]rule.Predicate{};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .any_group = &none }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .all_group = &none }, match));
}

test "matcher: allGroup requires every member to pass" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "foo" } };
    var prefix = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "fo" } };
    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "baz" } };

    var passing = [_]rule.Predicate{ .{ .eq = &hit }, .{ .starts_with = &prefix } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .all_group = &passing }, match));

    var failing = [_]rule.Predicate{ .{ .eq = &hit }, .{ .eq = &miss } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .all_group = &failing }, match));
}

test "matcher: evaluate conjoins the top level predicate list" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };
    const ctx: EvalContext = .{
        .allocator = std.testing.allocator,
        .source = src,
        .root = t.root(),
    };

    try std.testing.expectEqual(true, try evaluate(&.{}, match, ctx));

    var hit = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "foo" } };
    var miss = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "baz" } };
    try std.testing.expectEqual(false, try evaluate(&.{ .{ .eq = &hit }, .{ .eq = &miss } }, match, ctx));
}

test "matcher: regex match is false when it has no operands" {
    const fixtures = @import("engine-test").matcher;
    const mvzr = @import("mvzr");
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };

    var args = [_]rule.PredicateOperand{};
    const pred: rule.RegexPredicate = .{ .args = &args, .regex = mvzr.compile("^fo").? };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .match = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_match = pred }, match));
}

test "matcher: regex match is false for an unbound capture" {
    const fixtures = @import("engine-test").matcher;
    const mvzr = @import("mvzr");
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{null} };

    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.RegexPredicate = .{ .args = &args, .regex = mvzr.compile("^fo").? };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .match = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_match = pred }, match));
}

test "matcher: has finds a matching descendant of the subject" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f() { g(); h(); } function empty() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const with_calls = t.root().namedChild(0).?;
    const without_calls = t.root().namedChild(1).?;

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const hit: query.Match = .{ .nodes = &.{with_calls} };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .has = pred }, hit));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_has = pred }, hit));

    const miss: query.Match = .{ .nodes = &.{without_calls} };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .has = pred }, miss));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_has = pred }, miss));
}

test "matcher: has applies nested predicates to each candidate" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f() { g(); h(); } function empty() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const with_calls = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{with_calls} };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    var accept_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "h()" } };
    var accept = [_]rule.Predicate{.{ .eq = &accept_args }};
    const accepting: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &accept,
    };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .has = .{ .args = &args, .matcher = &accepting } }, match));

    var reject_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "z()" } };
    var reject = [_]rule.Predicate{.{ .eq = &reject_args }};
    const rejecting: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &reject,
    };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .has = .{ .args = &args, .matcher = &rejecting } }, match));
}

test "matcher: has rejects the subject matching itself" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f() { g(); h(); } function empty() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const subject = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{subject} };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("function_declaration") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .has = .{ .args = &args, .matcher = &nested } }, match));
}

test "matcher: has is false without a usable subject" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f() { g(); h(); } function empty() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const subject = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{ subject, null } };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };

    var two = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 0 } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .has = .{ .args = &two, .matcher = &nested } }, match));

    var string_subject = [_]rule.PredicateOperand{.{ .string = "f" }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .has = .{ .args = &string_subject, .matcher = &nested } }, match));

    var unbound = [_]rule.PredicateOperand{.{ .capture = 1 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .has = .{ .args = &unbound, .matcher = &nested } }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_has = .{ .args = &unbound, .matcher = &nested } }, match));
}

test "matcher: count compares the nested match total with every operator" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f() { g(); h(); } function empty() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const subject = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{subject} };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    const cases = [_]struct { op: expr.Compare, value: u32, expected: bool }{
        .{ .op = .eq, .value = 2, .expected = true },
        .{ .op = .ne, .value = 2, .expected = false },
        .{ .op = .gt, .value = 1, .expected = true },
        .{ .op = .ge, .value = 3, .expected = false },
        .{ .op = .lt, .value = 3, .expected = true },
        .{ .op = .le, .value = 1, .expected = false },
    };
    for (cases) |case| {
        const pred: rule.CountPredicate = .{
            .args = &args,
            .matcher = &nested,
            .compare = .{ .op = case.op, .value = case.value },
        };
        try std.testing.expectEqual(case.expected, try fixtures.evalOne(&t, src, .{ .count = pred }, match));
    }
}

test "matcher: count is false without a usable subject" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f() { g(); h(); } function empty() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{null} };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var unbound = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.CountPredicate = .{
        .args = &unbound,
        .matcher = &nested,
        .compare = .{ .op = .eq, .value = 0 },
    };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .count = pred }, match));
}

test "matcher: inside finds a matching ancestor of the subject" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function outer() { if (x) { function inner() { y; } } }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const statement = fixtures.firstOfKind(t.root(), "expression_statement").?;
    const outer_fn = t.root().namedChild(0).?;

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("if_statement") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const enclosed: query.Match = .{ .nodes = &.{statement} };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .inside = pred }, enclosed));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_inside = pred }, enclosed));

    const outside: query.Match = .{ .nodes = &.{outer_fn} };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .inside = pred }, outside));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_inside = pred }, outside));
}

test "matcher: inside excludes the subject matching itself" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function outer() { if (x) { function inner() { y; } } }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const outer_fn = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{outer_fn} };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("function_declaration") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .inside = .{ .args = &args, .matcher = &nested } }, match));
}

test "matcher: inside stops at an until boundary" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function outer() { if (x) { function inner() { y; } } }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const statement = fixtures.firstOfKind(t.root(), "expression_statement").?;
    const match: query.Match = .{ .nodes = &.{statement} };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("if_statement") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const until = [_]u16{t.sym("function_declaration")};

    const blocked: rule.NestedPredicate = .{ .args = &args, .matcher = &nested, .until_kinds = &until };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .inside = blocked }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_inside = blocked }, match));
}

test "matcher: inside accepts an ancestor reached before the until boundary" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function outer() { if (x) { function inner() { y; } } }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const statement = fixtures.firstOfKind(t.root(), "expression_statement").?;
    const match: query.Match = .{ .nodes = &.{statement} };

    var none = [_]rule.Predicate{};
    const nested: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("statement_block") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const until = [_]u16{t.sym("if_statement")};

    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested, .until_kinds = &until };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .inside = pred }, match));
}

test "matcher: inside applies nested predicates to candidate ancestors" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function outer() { if (x) { function inner() { y; } } }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const statement = fixtures.firstOfKind(t.root(), "expression_statement").?;
    const match: query.Match = .{ .nodes = &.{statement} };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    var outer_args = [_]rule.PredicateOperand{ .{ .capture = 1 }, .{ .string = "outer" } };
    var wants_outer = [_]rule.Predicate{.{ .eq = &outer_args }};
    const named_outer: rule.NestedMatcher = .{
        .pattern = .{
            .kind = .{ .symbol = t.sym("function_declaration") },
            .capture = 0,
            .fields = &.{.{
                .relation = .{ .field = t.field("name") },
                .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 1 },
            }},
        },
        .capture_count = 2,
        .root_capture_id = 0,
        .predicates = &wants_outer,
    };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .inside = .{ .args = &args, .matcher = &named_outer } }, match));

    var missing_args = [_]rule.PredicateOperand{ .{ .capture = 1 }, .{ .string = "missing" } };
    var wants_missing = [_]rule.Predicate{.{ .eq = &missing_args }};
    const named_missing: rule.NestedMatcher = .{
        .pattern = .{
            .kind = .{ .symbol = t.sym("function_declaration") },
            .capture = 0,
            .fields = &.{.{
                .relation = .{ .field = t.field("name") },
                .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 1 },
            }},
        },
        .capture_count = 2,
        .root_capture_id = 0,
        .predicates = &wants_missing,
    };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .inside = .{ .args = &args, .matcher = &named_missing } }, match));
}

test "matcher: parent only accepts the direct parent" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function outer() { if (x) { function inner() { y; } } }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const if_stmt = fixtures.firstOfKind(t.root(), "if_statement").?;
    const match: query.Match = .{ .nodes = &.{if_stmt} };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    var none = [_]rule.Predicate{};
    const block: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("statement_block") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &none,
    };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .parent = .{ .args = &args, .matcher = &block } }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_parent = .{ .args = &args, .matcher = &block } }, match));

    var grand_none = [_]rule.Predicate{};
    const grandparent: rule.NestedMatcher = .{
        .pattern = .{ .kind = .{ .symbol = t.sym("function_declaration") }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = &grand_none,
    };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .parent = .{ .args = &args, .matcher = &grandparent } }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_parent = .{ .args = &args, .matcher = &grandparent } }, match));
}

test "matcher: where is false without a metric context" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(a, b) {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const fn_node = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{fn_node} };

    const e: expr.Expr = .{ .compare = .{
        .op = .gt,
        .left = .{ .measure = .{ .measure = .params, .capture_id = 0 } },
        .right = .{ .number = 1 },
    } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .where = &e }, match));
}

test "matcher: where compares the params measure of the capture" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(a, b) {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var compiled = try metric.compile(std.testing.allocator, t.lang.family());
    defer compiled.deinit(std.testing.allocator);

    const fn_node = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{fn_node} };

    const above: expr.Expr = .{ .compare = .{
        .op = .gt,
        .left = .{ .measure = .{ .measure = .params, .capture_id = 0 } },
        .right = .{ .number = 1 },
    } };
    try std.testing.expectEqual(true, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &above }, match));

    const beyond: expr.Expr = .{ .compare = .{
        .op = .ge,
        .left = .{ .measure = .{ .measure = .params, .capture_id = 0 } },
        .right = .{ .number = 3 },
    } };
    try std.testing.expectEqual(false, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &beyond }, match));
}

test "matcher: where counts go parameters through the family adapter" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "package main\nfunc f(a int) {}";
    var t = test_tree.build(std.testing.allocator, .go, src);
    defer t.deinit(std.testing.allocator);

    var compiled = try metric.compile(std.testing.allocator, t.lang.family());
    defer compiled.deinit(std.testing.allocator);

    const fn_node = fixtures.firstOfKind(t.root(), "function_declaration").?;
    const match: query.Match = .{ .nodes = &.{fn_node} };

    const exactly_one: expr.Expr = .{ .compare = .{
        .op = .eq,
        .left = .{ .measure = .{ .measure = .params, .capture_id = 0 } },
        .right = .{ .number = 1 },
    } };
    try std.testing.expectEqual(true, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &exactly_one }, match));

    const more: expr.Expr = .{ .compare = .{
        .op = .gt,
        .left = .{ .measure = .{ .measure = .params, .capture_id = 0 } },
        .right = .{ .number = 1 },
    } };
    try std.testing.expectEqual(false, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &more }, match));
}

test "matcher: where text measure parses numeric capture text" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const n = 42;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var compiled = try metric.compile(std.testing.allocator, t.lang.family());
    defer compiled.deinit(std.testing.allocator);

    const number = fixtures.firstOfKind(t.root(), "number").?;
    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ number, ident } };

    const numeric: expr.Expr = .{ .compare = .{
        .op = .eq,
        .left = .{ .measure = .{ .measure = .text, .capture_id = 0 } },
        .right = .{ .number = 42 },
    } };
    try std.testing.expectEqual(true, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &numeric }, match));

    const non_numeric: expr.Expr = .{ .compare = .{
        .op = .eq,
        .left = .{ .measure = .{ .measure = .text, .capture_id = 1 } },
        .right = .{ .number = 42 },
    } };
    try std.testing.expectEqual(false, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &non_numeric }, match));
}

test "matcher: where is false for an unbound capture measure" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(a, b) {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var compiled = try metric.compile(std.testing.allocator, t.lang.family());
    defer compiled.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{null} };

    const e: expr.Expr = .{ .compare = .{
        .op = .ge,
        .left = .{ .measure = .{ .measure = .params, .capture_id = 0 } },
        .right = .{ .number = 0 },
    } };
    try std.testing.expectEqual(false, try fixtures.evalOneMetric(&t, src, &compiled, .{ .where = &e }, match));
}

test "matcher: renderMessage concatenates literals and capture text" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };
    const ctx: EvalContext = .{
        .allocator = std.testing.allocator,
        .source = src,
        .root = t.root(),
    };

    const segments = [_]rule.MessageSegment{
        .{ .literal = "name: " },
        .{ .placeholder = .{ .measure = .text, .capture_id = 0 } },
    };
    const msg = try renderMessage(std.testing.allocator, &segments, match, ctx);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings("name: foo", msg);
}

test "matcher: renderMessage falls back for an unbound text placeholder" {
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{null} };
    const ctx: EvalContext = .{
        .allocator = std.testing.allocator,
        .source = src,
        .root = t.root(),
    };

    const segments = [_]rule.MessageSegment{
        .{ .placeholder = .{ .measure = .text, .capture_id = 0 } },
    };
    const msg = try renderMessage(std.testing.allocator, &segments, match, ctx);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings("?", msg);
}

test "matcher: renderMessage renders numeric measures with a metric context" {
    const test_tree = @import("test_tree.zig");

    const src = "function f(a, b) {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var compiled = try metric.compile(std.testing.allocator, t.lang.family());
    defer compiled.deinit(std.testing.allocator);

    const fn_node = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{fn_node} };
    const ctx: EvalContext = .{
        .allocator = std.testing.allocator,
        .source = src,
        .root = t.root(),
        .metric = .{
            .allocator = std.testing.allocator,
            .compiled = &compiled,
            .fam = t.lang.family(),
        },
    };

    const segments = [_]rule.MessageSegment{
        .{ .literal = "params: " },
        .{ .placeholder = .{ .measure = .params, .capture_id = 0 } },
    };
    const msg = try renderMessage(std.testing.allocator, &segments, match, ctx);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings("params: 2", msg);
}

test "matcher: renderMessage falls back for measures without a metric context" {
    const test_tree = @import("test_tree.zig");

    const src = "function f(a, b) {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const fn_node = t.root().namedChild(0).?;
    const match: query.Match = .{ .nodes = &.{fn_node} };
    const ctx: EvalContext = .{
        .allocator = std.testing.allocator,
        .source = src,
        .root = t.root(),
    };

    const segments = [_]rule.MessageSegment{
        .{ .placeholder = .{ .measure = .params, .capture_id = 0 } },
    };
    const msg = try renderMessage(std.testing.allocator, &segments, match, ctx);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings("?", msg);
}

test "matcher: renderMessage falls back when the measure resolves to nothing" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "const foo = \"bar\";";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var compiled = try metric.compile(std.testing.allocator, t.lang.family());
    defer compiled.deinit(std.testing.allocator);

    const ident = fixtures.firstOfKind(t.root(), "identifier").?;
    const match: query.Match = .{ .nodes = &.{ident} };
    const ctx: EvalContext = .{
        .allocator = std.testing.allocator,
        .source = src,
        .root = t.root(),
        .metric = .{
            .allocator = std.testing.allocator,
            .compiled = &compiled,
            .fam = t.lang.family(),
        },
    };

    const segments = [_]rule.MessageSegment{
        .{ .placeholder = .{ .measure = .args, .capture_id = 0 } },
    };
    const msg = try renderMessage(std.testing.allocator, &segments, match, ctx);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings("?", msg);
}

test "matcher: follows finds a later sibling" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const first: query.Match = .{ .nodes = &.{block.namedChild(0).?} };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .follows = pred }, first));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_follows = pred }, first));

    const last: query.Match = .{ .nodes = &.{block.namedChild(2).?} };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = pred }, last));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_follows = pred }, last));
}

test "matcher: follows accepts a sibling starting at the subject's end byte" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    const subject = block.namedChild(0).?;
    const next = block.namedChild(1).?;
    try std.testing.expectEqual(subject.endByte(), next.startByte());

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const match: query.Match = .{ .nodes = &.{subject} };

    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .follows = .{ .args = &args, .matcher = &nested } }, match));
}

test "matcher: follows ignores earlier siblings" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    const match: query.Match = .{ .nodes = &.{block.namedChild(1).?} };

    var only_first = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "a();" } };
    var predicates = [_]rule.Predicate{.{ .eq = &only_first }};
    const nested = fixtures.simpleNested(&t, "expression_statement", &predicates);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = .{ .args = &args, .matcher = &nested } }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .precedes = .{ .args = &args, .matcher = &nested } }, match));
}

test "matcher: follows and precedes are false for an only child" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{fixtures.statementBlock(&t).namedChild(0).?} };

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = pred }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_follows = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .precedes = pred }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_precedes = pred }, match));
}

test "matcher: follows is false for a subject without a parent" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{t.root()} };

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "function_declaration", &none);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = pred }, match));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_follows = pred }, match));
}

test "matcher: follows applies nested predicates to each candidate" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{fixtures.statementBlock(&t).namedChild(0).?} };
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    var accept_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "c();" } };
    var accept = [_]rule.Predicate{.{ .eq = &accept_args }};
    const accepting = fixtures.simpleNested(&t, "expression_statement", &accept);
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .follows = .{ .args = &args, .matcher = &accepting } }, match));

    var reject_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "z();" } };
    var reject = [_]rule.Predicate{.{ .eq = &reject_args }};
    const rejecting = fixtures.simpleNested(&t, "expression_statement", &reject);
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = .{ .args = &args, .matcher = &rejecting } }, match));
}

test "matcher: follows does not descend into a sibling" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();(function(){b();});}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{fixtures.statementBlock(&t).namedChild(0).?} };

    var inner_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "b();" } };
    var predicates = [_]rule.Predicate{.{ .eq = &inner_args }};
    const nested = fixtures.simpleNested(&t, "expression_statement", &predicates);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = .{ .args = &args, .matcher = &nested } }, match));
}

test "matcher: precedes finds an earlier sibling" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const last: query.Match = .{ .nodes = &.{block.namedChild(2).?} };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .precedes = pred }, last));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_precedes = pred }, last));

    const first: query.Match = .{ .nodes = &.{block.namedChild(0).?} };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .precedes = pred }, first));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_precedes = pred }, first));
}

test "matcher: precedes accepts a sibling ending at the subject's start byte" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    const subject = block.namedChild(1).?;
    try std.testing.expectEqual(subject.startByte(), block.namedChild(0).?.endByte());

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const match: query.Match = .{ .nodes = &.{subject} };

    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .precedes = .{ .args = &args, .matcher = &nested } }, match));
}

test "matcher: follows and precedes are false without a usable subject" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const match: query.Match = .{ .nodes = &.{ fixtures.statementBlock(&t).namedChild(0).?, null } };

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);

    var unbound = [_]rule.PredicateOperand{.{ .capture = 1 }};
    const pred: rule.NestedPredicate = .{ .args = &unbound, .matcher = &nested };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_follows = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .precedes = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_precedes = pred }, match));

    var string_subject = [_]rule.PredicateOperand{.{ .string = "a();" }};
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .follows = .{ .args = &string_subject, .matcher = &nested } }, match));
}

test "matcher: between finds a candidate inside the open interval" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const spanning: query.Match = .{ .nodes = &.{ block.namedChild(0).?, block.namedChild(2).? } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .between = pred }, spanning));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_between = pred }, spanning));

    const adjacent: query.Match = .{ .nodes = &.{ block.namedChild(0).?, block.namedChild(1).? } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = pred }, adjacent));
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .not_between = pred }, adjacent));
}

test "matcher: between normalizes the order of its bounds" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const reversed: query.Match = .{ .nodes = &.{ block.namedChild(2).?, block.namedChild(0).? } };
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .between = pred }, reversed));
}

test "matcher: between excludes its own bounds" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    const same: query.Match = .{ .nodes = &.{ block.namedChild(0).?, block.namedChild(0).? } };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = pred }, same));
}

test "matcher: between is false for bounds in different parents" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();} function g(){d();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const first = fixtures.firstOfKind(t.root().namedChild(0).?, "statement_block").?;
    const second = fixtures.firstOfKind(t.root().namedChild(1).?, "statement_block").?;
    const match: query.Match = .{ .nodes = &.{ first.namedChild(0).?, second.namedChild(0).? } };

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_between = pred }, match));
}

test "matcher: between is false when a bound is unbound" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    const match: query.Match = .{ .nodes = &.{ block.namedChild(0).?, null } };

    var none = [_]rule.Predicate{};
    const nested = fixtures.simpleNested(&t, "expression_statement", &none);
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };
    const pred: rule.NestedPredicate = .{ .args = &args, .matcher = &nested };

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = pred }, match));
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .not_between = pred }, match));

    var single = [_]rule.PredicateOperand{.{ .capture = 0 }};
    const one: rule.NestedPredicate = .{ .args = &single, .matcher = &nested };
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = one }, match));
}

test "matcher: between applies nested predicates to interval candidates" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();b();c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    const match: query.Match = .{ .nodes = &.{ block.namedChild(0).?, block.namedChild(2).? } };
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };

    var accept_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "b();" } };
    var accept = [_]rule.Predicate{.{ .eq = &accept_args }};
    const accepting = fixtures.simpleNested(&t, "expression_statement", &accept);
    try std.testing.expectEqual(true, try fixtures.evalOne(&t, src, .{ .between = .{ .args = &args, .matcher = &accepting } }, match));

    var reject_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "c();" } };
    var reject = [_]rule.Predicate{.{ .eq = &reject_args }};
    const rejecting = fixtures.simpleNested(&t, "expression_statement", &reject);
    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = .{ .args = &args, .matcher = &rejecting } }, match));
}

test "matcher: between does not descend into interval candidates" {
    const fixtures = @import("engine-test").matcher;
    const test_tree = @import("test_tree.zig");

    const src = "function f(){a();(function(){b();});c();}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const block = fixtures.statementBlock(&t);
    const match: query.Match = .{ .nodes = &.{ block.namedChild(0).?, block.namedChild(2).? } };

    var inner_args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .string = "b();" } };
    var predicates = [_]rule.Predicate{.{ .eq = &inner_args }};
    const nested = fixtures.simpleNested(&t, "expression_statement", &predicates);
    var args = [_]rule.PredicateOperand{ .{ .capture = 0 }, .{ .capture = 1 } };

    try std.testing.expectEqual(false, try fixtures.evalOne(&t, src, .{ .between = .{ .args = &args, .matcher = &nested } }, match));
}
