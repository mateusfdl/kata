const std = @import("std");

const family_mod = @import("family/family.zig");
const OpenSpanStack = @import("open_span_stack.zig").OpenSpanStack;
const Node = @import("node.zig").Node;

const ByteInterval = OpenSpanStack.Interval;

pub const MetricKind = enum {
    function,
    branch,
    ternary,
    loop,
    case,
    switch_stmt,
    catch_clause,
    bool_op,
};

pub const Measures = struct {
    complexity: u32,
    nesting: u32,
};

/// Analysis owns its slices until deinit.
pub const Analysis = struct {
    allocator: std.mem.Allocator,
    spans: []const Span,
    owners: []const ?usize,
    root_start: u32,
    root_end: u32,

    pub fn deinit(self: *Analysis) void {
        self.allocator.free(self.owners);
        self.allocator.free(self.spans);
        self.* = undefined;
    }

    pub fn measures(self: *const Analysis) std.mem.Allocator.Error!Measures {
        var complexity: u32 = 1;
        for (self.spans, self.owners) |span, owner| {
            if (!isComplexityPoint(span.kind)) continue;
            if (!ownedByRoot(self.spans, owner, self.root_start, self.root_end)) continue;
            complexity += 1;
        }

        const keys = try self.allocator.alloc(?usize, self.spans.len);
        defer self.allocator.free(keys);
        for (keys, self.owners) |*key, owner| {
            key.* = if (ownedByRoot(self.spans, owner, self.root_start, self.root_end)) 0 else null;
        }

        const depths = try nestingDepths(self.allocator, self.spans, keys);
        defer self.allocator.free(depths);

        var nesting: u32 = 0;
        for (depths) |depth| nesting = @max(nesting, depth);

        return .{ .complexity = complexity, .nesting = nesting };
    }
};

const Container = struct {
    kind: MetricKind,
    end: u32,
};

pub fn classify(compiled: *const Compiled, node: Node) ?MetricKind {
    const id = node.kindId();
    if (id >= compiled.table.len) return null;
    const mk = compiled.table[id] orelse return null;
    if (mk == .bool_op) {
        const op = node.childByFieldName("operator") orelse return null;
        for (compiled.logical_operators) |logical_operator| {
            if (std.mem.eql(u8, op.kind(), logical_operator)) return mk;
        }
        return null;
    }
    return mk;
}

fn isComplexityPoint(kind: MetricKind) bool {
    return switch (kind) {
        .branch, .ternary, .loop, .case, .catch_clause, .bool_op => true,
        .function, .switch_stmt => false,
    };
}

fn isNestingConstruct(kind: MetricKind) bool {
    return switch (kind) {
        .branch, .loop, .switch_stmt, .catch_clause => true,
        .function, .ternary, .case, .bool_op => false,
    };
}

pub const Compiled = struct {
    table: []const ?MetricKind,
    logical_operators: []const []const u8,

    pub fn deinit(self: *Compiled, allocator: std.mem.Allocator) void {
        allocator.free(self.table);
    }
};

pub fn compile(
    allocator: std.mem.Allocator,
    fam: family_mod.Family,
) std.mem.Allocator.Error!Compiled {
    const adapter = family_mod.of(fam);
    return .{
        .table = try adapter.buildMetricTable(allocator),
        .logical_operators = adapter.logical_operators,
    };
}

const Span = struct {
    kind: MetricKind,
    start: u32,
    end: u32,
};

pub fn analyze(
    allocator: std.mem.Allocator,
    compiled: *const Compiled,
    root: Node,
) std.mem.Allocator.Error!Analysis {
    var list: std.ArrayList(Span) = .empty;
    errdefer list.deinit(allocator);
    try collectSpans(allocator, compiled, root, &list);

    const spans = try list.toOwnedSlice(allocator);
    errdefer allocator.free(spans);
    const owners = try computeOwners(allocator, spans);

    return .{
        .allocator = allocator,
        .spans = spans,
        .owners = owners,
        .root_start = root.startByte(),
        .root_end = root.endByte(),
    };
}

fn computeOwners(allocator: std.mem.Allocator, spans: []const Span) std.mem.Allocator.Error![]?usize {
    const owners = try allocator.alloc(?usize, spans.len);
    errdefer allocator.free(owners);

    var open_spans = try OpenSpanStack.init(allocator, spans.len);
    defer open_spans.deinit();

    for (spans, 0..) |span, i| {
        open_spans.prepare(spanInterval(span));
        owners[i] = innermostOpen(spans, open_spans.items(), span);
        if (span.kind == .function) open_spans.push(i, spanInterval(span));
    }

    return owners;
}

fn innermostOpen(spans: []const Span, open_spans: []const OpenSpanStack.Entry, span: Span) ?usize {
    var i = open_spans.len;
    while (i > 0) {
        i -= 1;
        const index = open_spans[i].index;
        if (containsSpan(spans[index], span)) return index;
    }
    return null;
}

/// a span collected under `node` belongs to `node` itself when no captured
/// function strictly contains it, or when the innermost one is `node` (the
/// query root is captured too, so it shows up as a function span).
fn ownedByRoot(spans: []const Span, owner: ?usize, root_start: u32, root_end: u32) bool {
    const fi = owner orelse return true;
    const f = spans[fi];
    return f.start == root_start and f.end == root_end;
}

pub fn positionOf(node: Node) ?u32 {
    if (node.parent() == null) return null;
    var ordinal: u32 = 1;
    var current = node;
    while (current.prevNamedSibling()) |prev| {
        ordinal += 1;
        current = prev;
    }
    return ordinal;
}

pub fn siblingsOf(node: Node) ?u32 {
    const container = node.parent() orelse return null;
    return container.namedChildCount();
}

pub fn lengthOf(node: Node) u32 {
    return node.endPosition().line - node.startPosition().line + 1;
}

pub fn paramsOf(node: Node, fam: family_mod.Family) ?u32 {
    return family_mod.of(fam).paramCount(node);
}

pub fn countNonExtraNamed(node: Node) u32 {
    var count: u32 = 0;
    var children = node.namedChildren();
    while (children.next()) |child| {
        if (child.isExtra()) continue;
        count += 1;
    }
    return count;
}

pub fn argsOf(node: Node, fam: family_mod.Family) ?u32 {
    return family_mod.of(fam).argCount(node);
}

fn collectSpans(
    allocator: std.mem.Allocator,
    compiled: *const Compiled,
    root: Node,
    spans: *std.ArrayList(Span),
) !void {
    var nodes = root.preorder();
    while (nodes.next()) |node| {
        if (classify(compiled, node)) |kind| {
            try spans.append(allocator, .{
                .kind = kind,
                .start = node.startByte(),
                .end = node.endByte(),
            });
        }
    }
}

fn containsSpan(outer: Span, inner: Span) bool {
    return spanInterval(outer).strictlyContains(spanInterval(inner));
}

fn spanInterval(span: Span) ByteInterval {
    return .init(span.start, span.end);
}

/// depth of every nesting construct: 1 + the number of enclosing levels that
/// share its owner key (spans with a null key, or that are not nesting
/// constructs, get depth 0). containers sharing a kind and end byte collapse
/// into one level: the nested if_statements of an `else if` chain all end at
/// the same byte, so a chain counts as a single level of indentation. the
/// construct's own (kind, end) is excluded for the same reason — an `else if`
/// link sits at the depth of its chain head, not one below it.
fn nestingDepths(
    allocator: std.mem.Allocator,
    spans: []const Span,
    keys: []const ?usize,
) std.mem.Allocator.Error![]u32 {
    const depths = try allocator.alloc(u32, spans.len);
    errdefer allocator.free(depths);

    @memset(depths, 0);

    var open_spans = try OpenSpanStack.init(allocator, spans.len);
    defer open_spans.deinit();
    var levels: std.ArrayList(Container) = .empty;
    defer levels.deinit(allocator);

    for (spans, 0..) |span, i| {
        open_spans.prepare(spanInterval(span));

        if (!isNestingConstruct(span.kind)) continue;
        const key = keys[i] orelse continue;

        levels.clearRetainingCapacity();
        for (open_spans.items()) |open_span| {
            const pi = open_span.index;
            const p_key = keys[pi] orelse continue;
            if (p_key != key) continue;

            const p = spans[pi];
            if (!containsSpan(p, span)) continue;
            const entry: Container = .{ .kind = p.kind, .end = p.end };

            if (entry.kind == span.kind and entry.end == span.end) continue;
            if (!hasContainer(levels.items, entry)) try levels.append(allocator, entry);
        }

        depths[i] = @intCast(levels.items.len + 1);

        open_spans.push(i, spanInterval(span));
    }

    return depths;
}

fn hasContainer(containers: []const Container, entry: Container) bool {
    for (containers) |c| {
        if (c.kind == entry.kind and c.end == entry.end) return true;
    }

    return false;
}

test "metric: ts table classifies decision points by kind" {
    const tsId = @import("engine-test").metrics.tsId;

    const gpa = std.testing.allocator;
    const table = try family_mod.of(.ts_family).buildMetricTable(gpa);
    defer gpa.free(table);

    try std.testing.expectEqual(MetricKind.branch, table[tsId("if_statement")].?);
    try std.testing.expectEqual(MetricKind.function, table[tsId("arrow_function")].?);
    try std.testing.expectEqual(MetricKind.function, table[tsId("method_definition")].?);
    try std.testing.expectEqual(MetricKind.ternary, table[tsId("ternary_expression")].?);
    try std.testing.expectEqual(MetricKind.loop, table[tsId("while_statement")].?);
    try std.testing.expectEqual(MetricKind.loop, table[tsId("for_in_statement")].?);
    try std.testing.expectEqual(MetricKind.switch_stmt, table[tsId("switch_statement")].?);
    try std.testing.expectEqual(MetricKind.case, table[tsId("switch_case")].?);
    try std.testing.expectEqual(MetricKind.catch_clause, table[tsId("catch_clause")].?);
    try std.testing.expectEqual(MetricKind.bool_op, table[tsId("binary_expression")].?);
    try std.testing.expectEqual(@as(?MetricKind, null), table[tsId("identifier")]);
}

test "metric: tsx-only kinds share the ts_family table" {
    const tsId = @import("engine-test").metrics.tsId;

    const gpa = std.testing.allocator;
    const table = try family_mod.of(.ts_family).buildMetricTable(gpa);
    defer gpa.free(table);

    try std.testing.expectEqual(MetricKind.branch, table[tsId("if_statement")].?);
    try std.testing.expectEqual(MetricKind.function, table[tsId("arrow_function")].?);
    try std.testing.expectEqual(@as(?MetricKind, null), table[tsId("jsx_element")]);
}

test "metric: go table classifies decision points by kind" {
    const goId = @import("engine-test").metrics.goId;

    const gpa = std.testing.allocator;
    const table = try family_mod.of(.go).buildMetricTable(gpa);
    defer gpa.free(table);

    try std.testing.expectEqual(MetricKind.function, table[goId("method_declaration")].?);
    try std.testing.expectEqual(MetricKind.function, table[goId("func_literal")].?);
    try std.testing.expectEqual(MetricKind.branch, table[goId("if_statement")].?);
    try std.testing.expectEqual(MetricKind.loop, table[goId("for_statement")].?);
    try std.testing.expectEqual(MetricKind.switch_stmt, table[goId("expression_switch_statement")].?);
    try std.testing.expectEqual(MetricKind.switch_stmt, table[goId("select_statement")].?);
    try std.testing.expectEqual(MetricKind.case, table[goId("communication_case")].?);
    try std.testing.expectEqual(MetricKind.bool_op, table[goId("binary_expression")].?);
    try std.testing.expectEqual(@as(?MetricKind, null), table[goId("identifier")]);
}

test "metric: zig table classifies decision points by kind" {
    const zigId = @import("engine-test").metrics.zigId;

    const gpa = std.testing.allocator;
    const table = try family_mod.of(.zig).buildMetricTable(gpa);
    defer gpa.free(table);

    try std.testing.expectEqual(MetricKind.function, table[zigId("function_declaration")].?);
    try std.testing.expectEqual(MetricKind.function, table[zigId("test_declaration")].?);
    try std.testing.expectEqual(MetricKind.branch, table[zigId("if_statement")].?);
    try std.testing.expectEqual(MetricKind.ternary, table[zigId("if_expression")].?);
    try std.testing.expectEqual(MetricKind.loop, table[zigId("while_statement")].?);
    try std.testing.expectEqual(MetricKind.loop, table[zigId("for_statement")].?);
    try std.testing.expectEqual(MetricKind.switch_stmt, table[zigId("switch_expression")].?);
    try std.testing.expectEqual(MetricKind.case, table[zigId("switch_case")].?);
    try std.testing.expectEqual(MetricKind.catch_clause, table[zigId("catch_expression")].?);
    try std.testing.expectEqual(MetricKind.bool_op, table[zigId("binary_expression")].?);
    try std.testing.expectEqual(@as(?MetricKind, null), table[zigId("identifier")]);
    try std.testing.expectEqual(@as(?MetricKind, null), table[zigId("try_expression")]);
    try std.testing.expectEqual(@as(?MetricKind, null), table[zigId("null_coercion_expression")]);
}

test "metric: bool-op refinement counts only logical binary operators in zig" {
    const collectBinary = @import("engine-test").metrics.collectBinary;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var compiled = try compile(gpa, .zig);
    defer compiled.deinit(gpa);

    var t = test_tree.build(gpa, .zig, "fn f(a: bool, b: u32, c: ?u32) void { _ = a and a; _ = a or a; _ = b + b; _ = c orelse 0; }");
    defer t.deinit(gpa);

    var binaries: std.ArrayList(Node) = .empty;
    defer binaries.deinit(gpa);
    try collectBinary(t.root(), &binaries, gpa);

    try std.testing.expectEqual(@as(usize, 4), binaries.items.len);
    for (binaries.items) |bin| {
        const op = bin.childByFieldName("operator").?.kind();
        const result = classify(&compiled, bin);
        if (std.mem.eql(u8, op, "+")) {
            try std.testing.expectEqual(@as(?MetricKind, null), result);
        } else {
            try std.testing.expectEqual(MetricKind.bool_op, result.?);
        }
    }
}

test "metric: zig complexity and nesting" {
    const firstOfKind = @import("engine-test").metrics.firstOfKind;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    const source =
        \\fn f(a: bool, b: bool) u32 {
        \\    if (a and b) {
        \\        while (a) {
        \\            if (b or a) {}
        \\        }
        \\    }
        \\    const x: u32 = if (a) 1 else 2;
        \\    switch (x) {
        \\        1 => {},
        \\        2 => {},
        \\        else => {},
        \\    }
        \\    const y = g() catch 0;
        \\    for (0..3) |_| {}
        \\    const z: ?u32 = null;
        \\    return z orelse y;
        \\}
    ;
    var t = test_tree.build(gpa, .zig, source);
    defer t.deinit(gpa);

    var compiled = try compile(gpa, .zig);
    defer compiled.deinit(gpa);
    const function = firstOfKind(t.root(), "function_declaration").?;
    var analysis = try analyze(gpa, &compiled, function);
    defer analysis.deinit();

    try std.testing.expectEqual(Measures{ .complexity = 13, .nesting = 3 }, try analysis.measures());
}

test "metric: zig params and args" {
    const firstOfKind = @import("engine-test").metrics.firstOfKind;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;

    var params_tree = test_tree.build(gpa, .zig, "fn f(self: *Self, a: u32, comptime T: type, args: anytype) void {}");
    defer params_tree.deinit(gpa);
    const params_function = firstOfKind(params_tree.root(), "function_declaration").?;
    try std.testing.expectEqual(@as(?u32, 4), paramsOf(params_function, .zig));

    var no_params_tree = test_tree.build(gpa, .zig, "fn g() void {}");
    defer no_params_tree.deinit(gpa);
    const no_params_function = firstOfKind(no_params_tree.root(), "function_declaration").?;
    try std.testing.expectEqual(@as(?u32, 0), paramsOf(no_params_function, .zig));

    var args_tree = test_tree.build(gpa, .zig, "const x = foo(1, 2, 3);");
    defer args_tree.deinit(gpa);
    const args_call = firstOfKind(args_tree.root(), "call_expression").?;
    try std.testing.expectEqual(@as(?u32, 3), argsOf(args_call, .zig));

    var no_args_tree = test_tree.build(gpa, .zig, "const x = foo();");
    defer no_args_tree.deinit(gpa);
    const no_args_call = firstOfKind(no_args_tree.root(), "call_expression").?;
    try std.testing.expectEqual(@as(?u32, 0), argsOf(no_args_call, .zig));

    var import_tree = test_tree.build(gpa, .zig, "const std = @import(\"std\");");
    defer import_tree.deinit(gpa);
    const import = firstOfKind(import_tree.root(), "builtin_function").?;
    try std.testing.expectEqual(@as(?u32, 1), argsOf(import, .zig));

    var panic_tree = test_tree.build(gpa, .zig, "fn f() void { @panic(\"x\"); }");
    defer panic_tree.deinit(gpa);
    const panic = firstOfKind(panic_tree.root(), "builtin_function").?;
    try std.testing.expectEqual(@as(?u32, 1), argsOf(panic, .zig));
}

test "metric: bool-op refinement counts only logical binary operators in ts" {
    const collectBinary = @import("engine-test").metrics.collectBinary;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var compiled = try compile(gpa, .ts_family);
    defer compiled.deinit(gpa);

    var t = test_tree.build(gpa, .ts, "const x = a && b || (c ?? d); const y = a + b;");
    defer t.deinit(gpa);

    var binaries: std.ArrayList(Node) = .empty;
    defer binaries.deinit(gpa);
    try collectBinary(t.root(), &binaries, gpa);

    var logical: usize = 0;
    var arithmetic: usize = 0;
    for (binaries.items) |bin| {
        const op = bin.childByFieldName("operator").?.kind();
        const result = classify(&compiled, bin);
        if (std.mem.eql(u8, op, "+")) {
            arithmetic += 1;
            try std.testing.expectEqual(@as(?MetricKind, null), result);
        } else {
            logical += 1;
            try std.testing.expectEqual(MetricKind.bool_op, result.?);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), logical);
    try std.testing.expectEqual(@as(usize, 1), arithmetic);
}

test "metric: bool-op refinement counts only logical binary operators in go" {
    const collectBinary = @import("engine-test").metrics.collectBinary;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var compiled = try compile(gpa, .go);
    defer compiled.deinit(gpa);

    var t = test_tree.build(gpa, .go, "package main\nfunc f(a bool, b int) {\n\t_ = a && a\n\t_ = b + b\n}\n");
    defer t.deinit(gpa);

    var binaries: std.ArrayList(Node) = .empty;
    defer binaries.deinit(gpa);
    try collectBinary(t.root(), &binaries, gpa);

    try std.testing.expectEqual(@as(usize, 2), binaries.items.len);
    for (binaries.items) |bin| {
        const op = bin.childByFieldName("operator").?.kind();
        const result = classify(&compiled, bin);
        if (std.mem.eql(u8, op, "&&")) {
            try std.testing.expectEqual(MetricKind.bool_op, result.?);
        } else {
            try std.testing.expectEqual(@as(?MetricKind, null), result);
        }
    }
}

test "metric: params preserves ts single-parameter fields" {
    const firstOfKind = @import("engine-test").metrics.firstOfKind;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var t = test_tree.build(gpa, .ts, "const f = value => value;");
    defer t.deinit(gpa);

    const arrow = firstOfKind(t.root(), "arrow_function").?;
    try std.testing.expectEqual(@as(?u32, 1), paramsOf(arrow, .ts_family));
}

test "metric: ts args count exact values" {
    const firstOfKind = @import("engine-test").metrics.firstOfKind;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var t = test_tree.build(gpa, .ts, "foo(1, 2);");
    defer t.deinit(gpa);

    const call = firstOfKind(t.root(), "call_expression").?;
    try std.testing.expectEqual(@as(?u32, 2), argsOf(call, .ts_family));
}

test "metric: go args count exact values" {
    const firstOfKind = @import("engine-test").metrics.firstOfKind;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var t = test_tree.build(gpa, .go, "package main\nfunc init() { f(a, b, c) }\n");
    defer t.deinit(gpa);

    const call = firstOfKind(t.root(), "call_expression").?;
    try std.testing.expectEqual(@as(?u32, 3), argsOf(call, .go));
}

test "metric: ts nullish coalescing increases complexity" {
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var t = test_tree.build(gpa, .ts, "function f(a, b) { return a ?? b; }");
    defer t.deinit(gpa);

    var compiled = try compile(gpa, .ts_family);
    defer compiled.deinit(gpa);
    var analysis = try analyze(gpa, &compiled, t.root().namedChild(0).?);
    defer analysis.deinit();

    try std.testing.expectEqual(Measures{ .complexity = 2, .nesting = 0 }, try analysis.measures());
}

test "metric: classify tolerates error nodes without indexing out of range" {
    const walkClassifyAll = @import("engine-test").metrics.walkClassifyAll;
    const test_tree = @import("test_tree.zig");

    const gpa = std.testing.allocator;
    var compiled = try compile(gpa, .ts_family);
    defer compiled.deinit(gpa);

    var t = test_tree.build(gpa, .ts, "function (");
    defer t.deinit(gpa);

    walkClassifyAll(t.root(), &compiled);
}
