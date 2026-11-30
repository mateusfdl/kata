const std = @import("std");
const ts = @import("tree_sitter");
const ast = @import("../../engine/ast.zig");
const convert = @import("../../engine/convert.zig");
const language = @import("../../engine/language.zig");
const parse_mod = @import("../../engine/parse.zig");

pub fn parse(grammar: *const ts.Language, source: []const u8) *ts.Tree {
    const parser = ts.Parser.create();
    defer parser.destroy();
    parser.setLanguage(grammar) catch unreachable;
    return parser.parseString(source, null).?;
}

fn remapId(table: []const u16, id: u16) u16 {
    return if (id < table.len) table[id] else 0;
}

const Walker = struct {
    tree: ast.Ast,
    grammar: *const ts.Language,
    kind_remap: []const u16,
    field_remap: []const u16,
    next: ast.NodeIndex = 0,

    fn visit(self: *Walker, tsn: ts.Node, expected_parent: ast.NodeIndex, expected_field: u16) !void {
        const index = self.next;
        self.next += 1;
        const stored = self.tree.nodes[index];

        try std.testing.expectEqual(remapId(self.kind_remap, tsn.kindId()), stored.kind);
        try std.testing.expectEqual(expected_field, stored.field_id);
        try std.testing.expectEqual(tsn.startByte(), stored.start_byte);
        try std.testing.expectEqual(tsn.endByte(), stored.end_byte);
        try std.testing.expectEqual(tsn.isNamed(), stored.flags.named);
        try std.testing.expectEqual(tsn.isExtra(), stored.flags.extra);
        try expectPosition(tsn.startPoint(), self.tree.positionAt(stored.start_byte));
        try expectPosition(tsn.endPoint(), self.tree.positionAt(stored.end_byte));
        try std.testing.expectEqual(expected_parent, stored.parent);

        var c: u32 = 0;
        while (c < tsn.childCount()) : (c += 1) {
            const child = tsn.child(c).?;
            const fname = tsn.fieldNameForChild(c);
            const field = if (fname) |name| self.field_remap[self.grammar.fieldIdForName(name)] else 0;
            try self.visit(child, index, field);
        }

        try std.testing.expectEqual(self.next, stored.subtree_end);
    }
};

fn expectPosition(expected: ts.Point, actual: ast.Position) !void {
    try std.testing.expectEqual(expected.row, actual.line);
    try std.testing.expectEqual(expected.column, actual.column);
}

pub fn expectClone(lang: language.Name, source: []const u8) !void {
    const grammar = language.grammar(lang);
    const tree = parse(grammar, source);
    defer tree.destroy();

    const kinds = try parse_mod.buildKinds(lang.family(), grammar, std.testing.allocator);
    defer std.testing.allocator.free(kinds.kind_remap);
    defer std.testing.allocator.free(kinds.field_remap);

    var cloned = try convert.build(lang.family(), kinds.kind_remap, kinds.field_remap, tree.rootNode(), source, std.testing.allocator);
    defer cloned.deinit(std.testing.allocator);

    var walker: Walker = .{
        .tree = cloned,
        .grammar = grammar,
        .kind_remap = kinds.kind_remap,
        .field_remap = kinds.field_remap,
    };
    try walker.visit(tree.rootNode(), ast.no_parent, 0);

    try std.testing.expectEqual(tree.rootNode().descendantCount(), cloned.nodes.len);
    try std.testing.expectEqual(cloned.nodes.len, walker.next);
}
