const std = @import("std");

const match_workspace = @import("match_workspace.zig");
const node = @import("node.zig");

const MatchWorkspace = match_workspace.MatchWorkspace;
const Node = node.Node;
const Error = std.mem.Allocator.Error;

pub const CaptureId = u16;
pub const ScanControl = enum {
    continue_scan,
    stop,
};

/// the kind gate for a pattern node. `symbol` and `anonymous` both match a node
/// by its kata kind id (u16); the two variants differ only so lowering can
/// resolve a named kind against `idfornodekind(name, true)` versus an anonymous
/// token against `(name, false)`. named and anonymous kata ids occupy disjoint
/// ranges, so at match time both are a plain integer compare. `symbols` matches
/// a node whose kata kind id is in the (sorted) set, used for a supertype
/// expanded to its concrete member kinds. `alternation` matches when any branch
/// matches, binding this pattern's capture either way.
pub const Kind = union(enum) {
    symbol: u16,
    anonymous: u16,
    symbols: []const u16,
    alternation: []const Pattern,
};

/// how a field pattern relates to its parent. `field` is a tree-sitter
/// field-tagged child, keyed by its field id (resolved at lower time);
/// `child` is any immediate named child (unanchored); `first_child` is the first
/// immediate named child that is not an extra; `children` is zero-or-more
/// immediate named children.
pub const Relation = union(enum) {
    field: u16,
    child,
    first_child,
    children,
};

pub const Field = struct {
    relation: Relation,
    pattern: Pattern,
};

pub const Pattern = struct {
    kind: Kind,
    text: ?[]const u8 = null,
    capture: ?CaptureId = null,
    fields: []const Field = &.{},
    absent_fields: []const u16 = &.{},
};

/// a single successful match: capture id -> bound node. slots left null were not
/// bound (e.g. an alternation branch that did not fire).
pub const Match = struct {
    nodes: []const ?Node,

    pub fn get(self: Match, id: CaptureId) ?Node {
        if (id >= self.nodes.len) return null;
        return self.nodes[id];
    }
};

/// Continuation for the enumerating recursion: `emit` yields a full match;
/// `fields` resumes the parent's remaining field patterns. Frames live on the
/// stack for the duration of the synchronous descent.
const Cont = union(enum) {
    emit,
    fields: struct {
        fields: []const Field,
        index: usize,
        parent: Node,
        min_child: u32,
        next: *const Cont,
        fired: ?*bool = null,
    },
};

pub fn streamWithWorkspace(
    workspace: *MatchWorkspace,
    pattern: *const Pattern,
    capture_count: usize,
    source: []const u8,
    root: Node,
    sink: anytype,
) Error!void {
    // The sink borrows active bindings and may not start a scan with this same
    // workspace. A reentrant scan would reset bindings still in use by emit.
    try workspace.reset(capture_count);
    _ = try walk(pattern, source, root, workspace.active(), sink);
}

pub fn streamAtWithWorkspace(
    workspace: *MatchWorkspace,
    pattern: *const Pattern,
    capture_count: usize,
    source: []const u8,
    n: Node,
    sink: anytype,
) Error!void {
    // Anchored dispatch shares the same borrowing and reentrancy contract as
    // streamWithWorkspace, but offers only n as a root candidate.
    try workspace.reset(capture_count);
    const emit: Cont = .emit;
    _ = try matchNode(pattern, source, n, workspace.active(), &emit, sink);
}

fn walk(pattern: *const Pattern, source: []const u8, n: Node, scratch: []?Node, collector: anytype) Error!ScanControl {
    var nodes = n.preorder();
    while (nodes.next()) |candidate| {
        const emit: Cont = .emit;
        const control = try matchNode(pattern, source, candidate, scratch, &emit, collector);
        if (control == .stop) return .stop;
    }
    return .continue_scan;
}

fn matchNode(
    pattern: *const Pattern,
    source: []const u8,
    n: Node,
    bindings: []?Node,
    cont: *const Cont,
    collector: anytype,
) Error!ScanControl {
    if (pattern.text) |expected| {
        const actual = n.text(source) orelse return .continue_scan;
        if (!std.mem.eql(u8, actual, expected)) return .continue_scan;
    }

    if (pattern.kind == .alternation) {
        var saved: ?Node = undefined;
        if (pattern.capture) |c| {
            saved = bindings[c];
            if (saved == null) bindings[c] = n;
        }
        defer if (pattern.capture) |c| {
            bindings[c] = saved;
        };

        for (pattern.kind.alternation) |*branch| {
            const control = try matchNode(branch, source, n, bindings, cont, collector);
            if (control == .stop) return .stop;
        }

        return .continue_scan;
    }

    if (!kindMatches(pattern, n)) return .continue_scan;

    var saved: ?Node = undefined;
    if (pattern.capture) |c| {
        saved = bindings[c];

        if (saved == null) bindings[c] = n;
    }
    defer if (pattern.capture) |c| {
        bindings[c] = saved;
    };

    for (pattern.absent_fields) |field_id| {
        if (n.childByFieldId(field_id) != null) return .continue_scan;
    }

    return matchFields(pattern.fields, 0, source, n, 0, bindings, cont, collector);
}

/// `min_child` is the lowest named-child index the next unanchored child may
/// bind, so a sequence of `child` patterns matches distinct siblings in tree
/// order (tree-sitter's unanchored-but-ordered semantics). `field` relations are
/// keyed by name and leave the sibling cursor untouched.
fn matchFields(
    fields: []const Field,
    index: usize,
    source: []const u8,
    parent: Node,
    min_child: u32,
    bindings: []?Node,
    next: *const Cont,
    collector: anytype,
) Error!ScanControl {
    if (index == fields.len) return invoke(next, source, bindings, collector);

    const field = &fields[index];

    switch (field.relation) {
        .field => |field_id| {
            const child = parent.childByFieldId(field_id) orelse return .continue_scan;
            const cont = fieldsCont(fields, index, parent, min_child, next);
            return matchNode(&field.pattern, source, child, bindings, &cont, collector);
        },
        .child => {
            var children = parent.namedChildren();
            var k: u32 = min_child;
            var skipped: u32 = 0;
            while (skipped < min_child) : (skipped += 1) _ = children.next() orelse return .continue_scan;
            while (children.next()) |child| : (k += 1) {
                const cont = fieldsCont(fields, index, parent, k + 1, next);
                const control = try matchNode(&field.pattern, source, child, bindings, &cont, collector);
                if (control == .stop) return .stop;
            }
            return .continue_scan;
        },
        .first_child => {
            var children = parent.namedChildren();
            var k: u32 = 0;
            while (children.next()) |child| : (k += 1) {
                if (child.isExtra()) continue;
                const cont = fieldsCont(fields, index, parent, k + 1, next);
                return matchNode(&field.pattern, source, child, bindings, &cont, collector);
            }
            return .continue_scan;
        },
        .children => return matchChildren(&field.pattern, source, parent, index, fields, min_child, bindings, next, collector),
    }
}

fn fieldsCont(fields: []const Field, index: usize, parent: Node, min_child: u32, next: *const Cont) Cont {
    return .{ .fields = .{
        .fields = fields,
        .index = index + 1,
        .parent = parent,
        .min_child = min_child,
        .next = next,
    } };
}

/// Zero-or-more immediate named children. With a single-node capture slot this
/// binds the first child at or after `min_child` that satisfies the full child
/// pattern (or none) and resumes once, since `*` is always satisfiable.
fn matchChildren(
    pattern: *const Pattern,
    source: []const u8,
    parent: Node,
    index: usize,
    fields: []const Field,
    min_child: u32,
    bindings: []?Node,
    next: *const Cont,
    collector: anytype,
) Error!ScanControl {
    var fired = false;
    var children = parent.namedChildren();
    var k: u32 = min_child;
    var skipped: u32 = 0;
    while (skipped < min_child) : (skipped += 1) _ = children.next() orelse return matchFields(fields, index + 1, source, parent, min_child, bindings, next, collector);
    while (children.next()) |child| : (k += 1) {
        var cont = fieldsCont(fields, index, parent, k + 1, next);
        cont.fields.fired = &fired;
        const control = try matchNode(pattern, source, child, bindings, &cont, collector);
        if (control == .stop) return .stop;
        if (fired) return .continue_scan;
    }

    return matchFields(fields, index + 1, source, parent, min_child, bindings, next, collector);
}

fn invoke(cont: *const Cont, source: []const u8, bindings: []?Node, collector: anytype) Error!ScanControl {
    return switch (cont.*) {
        .emit => collector.emit(bindings),
        .fields => |f| {
            if (f.fired) |flag| flag.* = true;

            return matchFields(f.fields, f.index, source, f.parent, f.min_child, bindings, f.next, collector);
        },
    };
}

fn orderU16(key: u16, item: u16) std.math.Order {
    return std.math.order(key, item);
}

fn kindMatches(pattern: *const Pattern, n: Node) bool {
    return switch (pattern.kind) {
        .symbol => |id| n.kindId() == id,
        .anonymous => |id| n.kindId() == id,
        .symbols => |ids| std.sort.binarySearch(u16, ids, n.kindId(), orderU16) != null,
        .alternation => |branches| {
            for (branches) |*branch| {
                if (kindMatches(branch, n)) return true;
            }

            return false;
        },
    };
}

test "query: symbol capture matches every occurrence" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "const a = b;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("a", matches[0].get(0).?.text(src).?);
    try std.testing.expectEqualStrings("b", matches[1].get(0).?.text(src).?);
}

test "query: field relation binds the field child" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "const a = 1;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("variable_declarator") },
        .fields = &.{.{
            .relation = .{ .field = t.field("name") },
            .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("a", matches[0].get(0).?.text(src).?);
}

test "query: text predicate gates a field pattern" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(); bar();";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const all_pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("function") },
            .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
        }},
    };
    const all_matches = try runMatches(arena.allocator(), &all_pattern, 1, src, t.root());
    try std.testing.expectEqual(@as(usize, 2), all_matches.len);

    const foo_pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("function") },
            .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0, .text = "foo" },
        }},
    };
    const foo_matches = try runMatches(arena.allocator(), &foo_pattern, 1, src, t.root());
    try std.testing.expectEqual(@as(usize, 1), foo_matches.len);
    try std.testing.expectEqual(@as(u32, 0), foo_matches[0].get(0).?.startByte());
    try std.testing.expectEqualStrings("foo", foo_matches[0].get(0).?.text(src).?);

    const baz_pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("function") },
            .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0, .text = "baz" },
        }},
    };
    const baz_matches = try runMatches(arena.allocator(), &baz_pattern, 1, src, t.root());
    try std.testing.expectEqual(@as(usize, 0), baz_matches.len);
}

test "query: text predicate gates the streamed root pattern" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(); bar();";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("identifier") },
        .capture = 0,
        .text = "bar",
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqual(@as(u32, 7), matches[0].get(0).?.startByte());
    try std.testing.expectEqualStrings("bar", matches[0].get(0).?.text(src).?);
}

test "query: text predicate gates an alternation pattern" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(); bar();";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .alternation = &.{
            .{ .kind = .{ .symbol = t.sym("identifier") } },
            .{ .kind = .{ .symbol = t.sym("property_identifier") } },
        } },
        .capture = 0,
        .text = "bar",
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("bar", matches[0].get(0).?.text(src).?);
    try std.testing.expectEqual(@as(u32, 7), matches[0].get(0).?.startByte());
}

test "query: first child relation binds the first named child" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(a, b);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("arguments") },
            .pattern = .{
                .kind = .{ .symbol = t.sym("arguments") },
                .fields = &.{
                    .{
                        .relation = .first_child,
                        .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
                    },
                },
            },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("a", matches[0].get(0).?.text(src).?);
}

test "query: first child relation rejects a match on a later child" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(1, a);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("arguments") },
            .pattern = .{
                .kind = .{ .symbol = t.sym("arguments") },
                .fields = &.{
                    .{
                        .relation = .first_child,
                        .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
                    },
                },
            },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 0), matches.len);
}

test "query: first child relation anchors the following child after it" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(a, b, c);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("arguments") },
            .pattern = .{
                .kind = .{ .symbol = t.sym("arguments") },
                .fields = &.{
                    .{
                        .relation = .first_child,
                        .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
                    },
                    .{
                        .relation = .child,
                        .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 1 },
                    },
                },
            },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 2, src, t.root());

    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("a", matches[0].get(0).?.text(src).?);
    try std.testing.expectEqualStrings("b", matches[0].get(1).?.text(src).?);
    try std.testing.expectEqualStrings("a", matches[1].get(0).?.text(src).?);
    try std.testing.expectEqualStrings("c", matches[1].get(1).?.text(src).?);
}

test "query: first child relation skips a leading comment" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "foo(/* c */ a);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("call_expression") },
        .fields = &.{.{
            .relation = .{ .field = t.field("arguments") },
            .pattern = .{
                .kind = .{ .symbol = t.sym("arguments") },
                .fields = &.{
                    .{
                        .relation = .first_child,
                        .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
                    },
                },
            },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("a", matches[0].get(0).?.text(src).?);
}

test "query: unanchored child yields one match per satisfying child" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "class C { foo() {} bar() {} }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("class_body") },
        .fields = &.{.{
            .relation = .child,
            .pattern = .{ .kind = .{ .symbol = t.sym("method_definition") }, .capture = 0 },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expect(std.mem.startsWith(u8, matches[0].get(0).?.text(src).?, "foo"));
    try std.testing.expect(std.mem.startsWith(u8, matches[1].get(0).?.text(src).?, "bar"));
}

test "query: alternation matches any branch kind" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "function f() {} const g = () => {};";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .alternation = &.{
            .{ .kind = .{ .symbol = t.sym("function_declaration") } },
            .{ .kind = .{ .symbol = t.sym("arrow_function") } },
        } },
        .capture = 0,
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 2), matches.len);
}

test "query: anonymous token under a field" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "const c = a && b;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("binary_expression") },
        .capture = 0,
        .fields = &.{.{
            .relation = .{ .field = t.field("operator") },
            .pattern = .{ .kind = .{ .anonymous = t.tok("&&") } },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("a && b", matches[0].get(0).?.text(src).?);
}

test "query: symbols set matches any member kind with fields applied once" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "class C {} abstract class D {} function f() {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var members = [_]u16{ t.sym("class_declaration"), t.sym("abstract_class_declaration") };
    std.mem.sort(u16, &members, {}, std.sort.asc(u16));

    const pattern: Pattern = .{
        .kind = .{ .symbols = &members },
        .capture = 0,
        .fields = &.{.{
            .relation = .{ .field = t.field("name") },
            .pattern = .{ .kind = .{ .symbol = t.sym("type_identifier") }, .capture = 1 },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 2, src, t.root());

    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expect(std.mem.startsWith(u8, matches[0].get(0).?.text(src).?, "class C"));
    try std.testing.expectEqualStrings("C", matches[0].get(1).?.text(src).?);
    try std.testing.expect(std.mem.startsWith(u8, matches[1].get(0).?.text(src).?, "abstract class D"));
    try std.testing.expectEqualStrings("D", matches[1].get(1).?.text(src).?);
}

test "query: absent field excludes nodes that have it" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "let x; let y = 1;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("variable_declarator") },
        .capture = 0,
        .absent_fields = &.{t.field("value")},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("x", matches[0].get(0).?.text(src).?);
}

test "query: children relation rejects a child failing its nested constraint" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "function f() { return 1; }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("statement_block") },
        .fields = &.{.{
            .relation = .children,
            .pattern = .{
                .kind = .{ .symbol = t.sym("return_statement") },
                .capture = 0,
                .fields = &.{.{
                    .relation = .child,
                    .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") } },
                }},
            },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expect(matches[0].get(0) == null);
}

test "query: children relation binds a later child when an earlier one fails" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "function f() { return 1; return g(); }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("statement_block") },
        .fields = &.{.{
            .relation = .children,
            .pattern = .{
                .kind = .{ .symbol = t.sym("return_statement") },
                .capture = 0,
                .fields = &.{.{
                    .relation = .child,
                    .pattern = .{ .kind = .{ .symbol = t.sym("call_expression") } },
                }},
            },
        }},
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("return g();", matches[0].get(0).?.text(src).?);
}

test "query: a repeated capture keeps its first binding" {
    const runMatches = @import("engine-test").query.runMatches;
    const test_tree = @import("test_tree.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const src = "a + b;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("binary_expression") },
        .fields = &.{
            .{
                .relation = .{ .field = t.field("left") },
                .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
            },
            .{
                .relation = .{ .field = t.field("right") },
                .pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 },
            },
        },
    };
    const matches = try runMatches(arena.allocator(), &pattern, 1, src, t.root());

    try std.testing.expectEqual(@as(usize, 1), matches.len);
    try std.testing.expectEqualStrings("a", matches[0].get(0).?.text(src).?);
}

test "query: stream stops enumeration when the sink requests it" {
    const test_tree = @import("test_tree.zig");

    const src = "a; b; c;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 };

    const FirstOnly = struct {
        emits: usize = 0,

        pub fn emit(self: *@This(), bindings: []const ?Node) std.mem.Allocator.Error!ScanControl {
            _ = bindings;
            self.emits += 1;
            return .stop;
        }
    };
    var workspace = match_workspace.MatchWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var sink: FirstOnly = .{};
    try streamWithWorkspace(&workspace, &pattern, 1, src, t.root(), &sink);

    try std.testing.expectEqual(@as(usize, 1), sink.emits);
}

test "query: stop exits alternation before the next branch" {
    const test_tree = @import("test_tree.zig");

    const src = "a;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .alternation = &.{
            .{ .kind = .{ .symbol = t.sym("identifier") } },
            .{ .kind = .{ .symbol = t.sym("identifier") } },
        } },
        .capture = 0,
    };
    const FirstOnly = struct {
        emits: usize = 0,

        pub fn emit(self: *@This(), bindings: []const ?Node) std.mem.Allocator.Error!ScanControl {
            _ = bindings;
            self.emits += 1;
            return .stop;
        }
    };
    var workspace = match_workspace.MatchWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var sink: FirstOnly = .{};
    try streamWithWorkspace(&workspace, &pattern, 1, src, t.root(), &sink);

    try std.testing.expectEqual(@as(usize, 1), sink.emits);
}

test "query: stop exits child enumeration before the next child" {
    const test_tree = @import("test_tree.zig");

    const src = "class C { foo() {} bar() {} }";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{
        .kind = .{ .symbol = t.sym("class_body") },
        .fields = &.{.{
            .relation = .child,
            .pattern = .{ .kind = .{ .symbol = t.sym("method_definition") }, .capture = 0 },
        }},
    };
    const FirstOnly = struct {
        emits: usize = 0,

        pub fn emit(self: *@This(), bindings: []const ?Node) std.mem.Allocator.Error!ScanControl {
            _ = bindings;
            self.emits += 1;
            return .stop;
        }
    };
    var workspace = match_workspace.MatchWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var sink: FirstOnly = .{};
    try streamWithWorkspace(&workspace, &pattern, 1, src, t.root(), &sink);

    try std.testing.expectEqual(@as(usize, 1), sink.emits);
}

test "query: streamAt only offers the anchored node" {
    const test_tree = @import("test_tree.zig");

    const src = "a; b;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const pattern: Pattern = .{ .kind = .{ .symbol = t.sym("identifier") }, .capture = 0 };

    const Counter = struct {
        emits: usize = 0,

        pub fn emit(self: *@This(), bindings: []const ?Node) std.mem.Allocator.Error!ScanControl {
            _ = bindings;
            self.emits += 1;
            return .continue_scan;
        }
    };

    var root_workspace = match_workspace.MatchWorkspace.init(std.testing.allocator);
    defer root_workspace.deinit();
    var root_sink: Counter = .{};
    try streamAtWithWorkspace(&root_workspace, &pattern, 1, src, t.root(), &root_sink);
    try std.testing.expectEqual(@as(usize, 0), root_sink.emits);

    var nodes = t.root().preorder();
    var identifier: ?Node = null;
    while (nodes.next()) |candidate| {
        if (candidate.kindId() == t.sym("identifier")) {
            identifier = candidate;
            break;
        }
    }

    var identifier_workspace = match_workspace.MatchWorkspace.init(std.testing.allocator);
    defer identifier_workspace.deinit();
    var identifier_sink: Counter = .{};
    try streamAtWithWorkspace(&identifier_workspace, &pattern, 1, src, identifier.?, &identifier_sink);
    try std.testing.expectEqual(@as(usize, 1), identifier_sink.emits);
}
