const std = @import("std");
const ts = @import("tree_sitter");
const family = @import("../../engine/family/family.zig");
const language = @import("../../engine/language.zig");

pub fn anonId(comptime kinds: type, token: []const u8) u16 {
    for (kinds.anon_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, token)) return kinds.anon_base + @as(u16, @intCast(i));
    }
    unreachable;
}

fn walkRoundTrip(grammar: *const ts.Language, remap: []const u16, n: ts.Node) !void {
    const symbol = n.kindId();
    if (symbol < remap.len) {
        const resolved = grammar.idForNodeKind(n.kind(), n.isNamed());
        const via_name = if (resolved < remap.len) remap[resolved] else 0;
        try std.testing.expectEqual(remap[symbol], via_name);
    }
    var i: u32 = 0;
    while (i < n.childCount()) : (i += 1) {
        if (n.child(i)) |c| try walkRoundTrip(grammar, remap, c);
    }
}

pub fn roundTrip(lang: language.Name, source: []const u8) !void {
    const grammar = language.grammar(lang);
    const remap = try family.of(lang.family()).buildKindRemap(grammar, std.testing.allocator);
    defer std.testing.allocator.free(remap);

    const parser = ts.Parser.create();
    defer parser.destroy();
    try parser.setLanguage(grammar);
    const tree = parser.parseString(source, null).?;
    defer tree.destroy();

    try walkRoundTrip(grammar, remap, tree.rootNode());
}
