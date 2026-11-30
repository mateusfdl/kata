const std = @import("std");

const ast = @import("ast.zig");
const src_location = @import("source_location.zig");
const family = @import("family/family.zig");

pub const Position = src_location.Position;

pub const PreorderIterator = struct {
    tree: *const ast.Ast,
    next_index: ast.NodeIndex,
    end: ast.NodeIndex,

    pub fn next(self: *PreorderIterator) ?Node {
        if (self.next_index >= self.end) return null;

        const current = self.next_index;
        self.next_index += 1;
        return Node.fromKata(self.tree, current);
    }
};

pub const ChildIterator = struct {
    tree: *const ast.Ast,
    next_index: ast.NodeIndex,
    end: ast.NodeIndex,
    named_only: bool,

    pub fn next(self: *ChildIterator) ?Node {
        while (self.next_index < self.end) {
            const current = self.next_index;
            self.next_index = self.tree.nodes[current].subtree_end;
            if (!self.named_only or self.tree.nodes[current].flags.named) return Node.fromKata(self.tree, current);
        }

        return null;
    }
};

/// a handle over a single node in kata's flat `ast`. every consumer (matcher,
/// metrics, facts) talks to this surface rather than the store directly, so the
/// node representation can change without touching them.
pub const Node = struct {
    tree: *const ast.Ast,
    index: ast.NodeIndex,

    pub fn fromKata(tree: *const ast.Ast, index: ast.NodeIndex) Node {
        return .{ .tree = tree, .index = index };
    }

    fn stored(self: Node) ast.StoredNode {
        return self.tree.nodes[self.index];
    }

    pub fn kind(self: Node) []const u8 {
        return family.of(self.tree.family).kindName(self.stored().kind);
    }

    pub fn kindId(self: Node) u16 {
        return self.stored().kind;
    }

    pub fn startByte(self: Node) u32 {
        return self.stored().start_byte;
    }

    pub fn endByte(self: Node) u32 {
        return self.stored().end_byte;
    }

    pub fn startPosition(self: Node) Position {
        return self.tree.positionAt(self.stored().start_byte);
    }

    pub fn endPosition(self: Node) Position {
        return self.tree.positionAt(self.stored().end_byte);
    }

    pub fn range(self: Node) src_location.Range {
        return .{
            .start = self.startPosition(),
            .end = self.endPosition(),
        };
    }

    pub fn parent(self: Node) ?Node {
        const p = self.stored().parent;
        return if (p == ast.no_parent) null else fromKata(self.tree, p);
    }

    pub fn preorder(self: Node) PreorderIterator {
        return .{
            .tree = self.tree,
            .next_index = self.index,
            .end = self.stored().subtree_end,
        };
    }

    pub fn children(self: Node) ChildIterator {
        return self.childIterator(false);
    }

    pub fn namedChildren(self: Node) ChildIterator {
        return self.childIterator(true);
    }

    pub fn child(self: Node, index: u32) ?Node {
        return self.childAt(index, false);
    }

    pub fn namedChild(self: Node, index: u32) ?Node {
        return self.childAt(index, true);
    }

    pub fn namedChildCount(self: Node) u32 {
        return self.countChildren(true);
    }

    pub fn childByFieldName(self: Node, name: []const u8) ?Node {
        const field_id = family.of(self.tree.family).fieldId(name);
        if (field_id == 0) return null;
        return self.childByFieldId(field_id);
    }

    pub fn childByFieldId(self: Node, field_id: u16) ?Node {
        const nodes = self.tree.nodes;
        const end = self.stored().subtree_end;

        var j = self.index + 1;
        while (j < end) : (j = nodes[j].subtree_end) {
            if (nodes[j].field_id == field_id) return fromKata(self.tree, j);
        }

        return null;
    }

    pub fn prevNamedSibling(self: Node) ?Node {
        const nodes = self.tree.nodes;
        const p = self.stored().parent;
        if (p == ast.no_parent) return null;

        const end = nodes[p].subtree_end;

        var prev: ?ast.NodeIndex = null;
        var j = p + 1;
        while (j < end and j != self.index) : (j = nodes[j].subtree_end) {
            if (nodes[j].flags.named) prev = j;
        }

        return if (prev) |pi| fromKata(self.tree, pi) else null;
    }

    pub fn isExtra(self: Node) bool {
        return self.stored().flags.extra;
    }

    pub fn fieldName(self: Node) ?[]const u8 {
        return family.of(self.tree.family).fieldName(self.stored().field_id);
    }

    pub fn eql(self: Node, other: Node) bool {
        return self.tree == other.tree and self.index == other.index;
    }

    /// source text this node spans, or null when the node reaches past the end
    /// of `source` (a node from a different parse).
    pub fn text(self: Node, source: []const u8) ?[]const u8 {
        const end = self.endByte();

        if (end > source.len) return null;

        return source[self.startByte()..end];
    }

    fn countChildren(self: Node, named_only: bool) u32 {
        const nodes = self.tree.nodes;
        const end = self.stored().subtree_end;
        var count: u32 = 0;
        var j = self.index + 1;

        while (j < end) : (j = nodes[j].subtree_end) {
            if (!named_only or nodes[j].flags.named) count += 1;
        }

        return count;
    }

    fn childIterator(self: Node, named_only: bool) ChildIterator {
        return .{
            .tree = self.tree,
            .next_index = self.index + 1,
            .end = self.stored().subtree_end,
            .named_only = named_only,
        };
    }

    fn childAt(self: Node, index: u32, named_only: bool) ?Node {
        const nodes = self.tree.nodes;
        const end = self.stored().subtree_end;
        var seen: u32 = 0;
        var j = self.index + 1;

        while (j < end) : (j = nodes[j].subtree_end) {
            if (!named_only or nodes[j].flags.named) {
                if (seen == index) return fromKata(self.tree, j);
                seen += 1;
            }
        }

        return null;
    }
};

test "node: kind, byte span, and text of the root" {
    const test_tree = @import("test_tree.zig");

    const src = "const x = 42;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const root = t.root();
    try std.testing.expectEqualStrings("program", root.kind());
    try std.testing.expectEqual(@as(u32, 0), root.startByte());
    try std.testing.expectEqual(@as(u32, src.len), root.endByte());
    try std.testing.expectEqualStrings(src, root.text(src).?);
}

test "node: field child, points, parent identity" {
    const test_tree = @import("test_tree.zig");

    const src = "const x = 42;\n";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const root = t.root();
    const decl = root.namedChild(0).?;
    const declarator = decl.namedChild(0).?;

    const name = declarator.childByFieldName("name").?;
    try std.testing.expectEqualStrings("identifier", name.kind());
    try std.testing.expectEqualStrings("x", name.text(src).?);
    try std.testing.expectEqual(@as(u32, 0), name.startPosition().line);
    try std.testing.expectEqual(@as(u32, 6), name.startPosition().column);

    const value = declarator.childByFieldName("value").?;
    try std.testing.expectEqualStrings("42", value.text(src).?);

    try std.testing.expect(name.parent().?.eql(declarator));
    try std.testing.expect(!name.eql(value));
}

test "node: field child by id resolves the same node as by name" {
    const nk = @import("node_kinds");
    const test_tree = @import("test_tree.zig");

    const src = "const x = 42;\n";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const declarator = t.root().namedChild(0).?.namedChild(0).?;
    const name_field: u16 = @intFromEnum(nk.ts_family.Field.name);

    const by_id = declarator.childByFieldId(name_field).?;
    const by_name = declarator.childByFieldName("name").?;
    try std.testing.expect(by_id.eql(by_name));
    try std.testing.expectEqualStrings("x", by_id.text(src).?);

    const missing_field: u16 = @intFromEnum(nk.ts_family.Field.condition);
    try std.testing.expectEqual(@as(?@TypeOf(by_id), null), declarator.childByFieldId(missing_field));
}

test "node: named-sibling navigation and count" {
    const test_tree = @import("test_tree.zig");

    const src = "f(a, b, c);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const root = t.root();
    const call = root.namedChild(0).?.namedChild(0).?;
    const args = call.childByFieldName("arguments").?;

    try std.testing.expectEqual(@as(u32, 3), args.namedChildCount());

    const last = args.namedChild(2).?;
    try std.testing.expectEqualStrings("c", last.text(src).?);
    try std.testing.expectEqualStrings("b", last.prevNamedSibling().?.text(src).?);
}

test "node: comment inside params is extra" {
    const test_tree = @import("test_tree.zig");

    const src = "function f(/* c */ a) {}";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const root = t.root();
    const func = root.namedChild(0).?;
    const params = func.childByFieldName("parameters").?;

    var saw_extra = false;
    var i: u32 = 0;
    while (i < params.namedChildCount()) : (i += 1) {
        if (params.namedChild(i).?.isExtra()) saw_extra = true;
    }
    try std.testing.expect(saw_extra);
}

test "node: named symbol and anonymous token kinds" {
    const test_tree = @import("test_tree.zig");

    const src = "x;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const root = t.root();
    const stmt = root.namedChild(0).?;

    const identifier = stmt.child(0).?;
    try std.testing.expectEqualStrings("identifier", identifier.kind());

    const semicolon = stmt.child(1).?;
    try std.testing.expectEqualStrings(";", semicolon.kind());
}

test "node: text is null when span exceeds the given source" {
    const test_tree = @import("test_tree.zig");

    const src = "const x = 42;";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?[]const u8, null), t.root().text("short"));
}

test "node: preorder visits each subtree node once" {
    const test_tree = @import("test_tree.zig");

    const src = "const x = call(1);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    var nodes = t.root().preorder();
    var count: usize = 0;
    while (nodes.next()) |_| count += 1;

    try std.testing.expectEqual(t.ast.nodes.len, count);
}

test "node: child iterators visit direct children in source order" {
    const test_tree = @import("test_tree.zig");

    const src = "f(a, b);";
    var t = test_tree.build(std.testing.allocator, .ts, src);
    defer t.deinit(std.testing.allocator);

    const call = t.root().namedChild(0).?.namedChild(0).?;
    const args = call.childByFieldName("arguments").?;

    var all = args.children();
    try std.testing.expectEqualStrings("(", all.next().?.text(src).?);
    try std.testing.expectEqualStrings("a", all.next().?.text(src).?);
    try std.testing.expectEqualStrings(",", all.next().?.text(src).?);
    try std.testing.expectEqualStrings("b", all.next().?.text(src).?);
    try std.testing.expectEqualStrings(")", all.next().?.text(src).?);
    try std.testing.expectEqual(@as(?@TypeOf(args), null), all.next());

    var named = args.namedChildren();
    try std.testing.expectEqualStrings("a", named.next().?.text(src).?);
    try std.testing.expectEqualStrings("b", named.next().?.text(src).?);
    try std.testing.expectEqual(@as(?@TypeOf(args), null), named.next());
}
