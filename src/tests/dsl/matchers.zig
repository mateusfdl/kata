const std = @import("std");

const ast = @import("../../dsl/ast.zig");
const engine = @import("engine");
const fact_compile = @import("../../dsl/fact_compile.zig");
const tokenizer = @import("../../dsl/tokenizer.zig");
const utils = @import("utils.zig");

pub fn expectToken(source: []const u8, kind: tokenizer.TokenKind, lexeme: []const u8) !void {
    var diag: tokenizer.Diagnostic = .{};
    var t = tokenizer.Tokenizer.init(source, &diag);
    const token = try t.next();
    try std.testing.expectEqual(kind, token.kind);
    try std.testing.expectEqualStrings(lexeme, token.lexeme);
}

pub fn expectFieldRelation(expected: []const u8, relation: ast.PatternRelation) !void {
    switch (relation) {
        .field => |field| try std.testing.expectEqualStrings(expected, field),
        else => return error.TestUnexpectedResult,
    }
}

pub fn expectFactError(source: []const u8, expected: fact_compile.Error, detail: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file = try utils.parseRuleFile(arena, source);
    var diag: engine.rule.Diagnostic = .{};

    try std.testing.expectError(expected, fact_compile.compile(arena, file, &diag));
    try std.testing.expectEqualStrings(detail, diag.detail);
}
