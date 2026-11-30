const std = @import("std");
const matcher = @import("../../engine/matcher.zig");
const metric = @import("../../engine/metric.zig");
const Node = @import("../../engine/node.zig").Node;
const query = @import("../../engine/query.zig");
const rule = @import("../../engine/rule.zig");
const test_tree = @import("../../engine/test_tree.zig");

pub fn firstOfKind(n: Node, kind_name: []const u8) ?Node {
    if (std.mem.eql(u8, n.kind(), kind_name)) return n;

    var i: u32 = 0;
    while (i < n.namedChildCount()) : (i += 1) {
        const child = n.namedChild(i) orelse continue;
        if (firstOfKind(child, kind_name)) |found| return found;
    }

    return null;
}

pub fn evalOne(
    t: *const test_tree.Tree,
    source: []const u8,
    pred: rule.Predicate,
    match: query.Match,
) std.mem.Allocator.Error!bool {
    return matcher.evaluate(&.{pred}, match, .{
        .allocator = std.testing.allocator,
        .source = source,
        .root = t.root(),
    });
}

pub fn evalOneMetric(
    t: *const test_tree.Tree,
    source: []const u8,
    compiled: *const metric.Compiled,
    pred: rule.Predicate,
    match: query.Match,
) std.mem.Allocator.Error!bool {
    return matcher.evaluate(&.{pred}, match, .{
        .allocator = std.testing.allocator,
        .source = source,
        .root = t.root(),
        .metric = .{
            .allocator = std.testing.allocator,
            .compiled = compiled,
            .fam = t.lang.family(),
        },
    });
}

pub fn statementBlock(t: *const test_tree.Tree) Node {
    return firstOfKind(t.root(), "statement_block").?;
}

pub fn simpleNested(t: *const test_tree.Tree, kind_name: []const u8, predicates: []rule.Predicate) rule.NestedMatcher {
    return .{
        .pattern = .{ .kind = .{ .symbol = t.sym(kind_name) }, .capture = 0 },
        .capture_count = 1,
        .root_capture_id = 0,
        .predicates = predicates,
    };
}
