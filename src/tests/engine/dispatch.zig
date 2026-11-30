const std = @import("std");
const OwnedArena = @import("shared").owned_arena.OwnedArena;
const query = @import("../../engine/query.zig");
const rule = @import("../../engine/rule.zig");
const rule_compiler = @import("../../engine/rule_compiler.zig");

pub fn compiledPattern(arena: std.mem.Allocator, rule_id: []const u8, kind: query.Kind) !rule.CompiledPattern {
    return .{
        .pattern = .{ .kind = kind },
        .capture_count = 0,
        .match_capture_id = null,
        .meta = .{
            .predicates = try arena.alloc(rule.Predicate, 0),
            .message = null,
            .rule_id = rule_id,
        },
    };
}

pub fn brokenCompileLang(
    allocator: std.mem.Allocator,
    lang: @import("../../engine/language.zig").Name,
    raws: []const rule.RawRule,
    diag: *rule.Diagnostic,
) rule_compiler.CompileError!?rule.CompiledRule {
    _ = raws;
    _ = diag;
    if (lang != .ts) return null;

    const owned_arena = try OwnedArena.create(allocator);
    errdefer owned_arena.deinit();
    const a = owned_arena.allocator();
    const patterns = try a.alloc(rule.CompiledPattern, 1);
    patterns[0] = try compiledPattern(a, "broken", .{ .alternation = &.{} });

    return .{
        .patterns = patterns,
        .needs_measures = false,
        .arena = owned_arena,
    };
}
