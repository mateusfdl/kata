const std = @import("std");

const engine = @import("engine");
const utils = @import("utils.zig");

pub fn compileRule(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    lang: engine.language.Name,
    source: []const u8,
) !engine.rule.CompiledRule {
    var compiled = try utils.compileLocal(gpa, arena, lang, source);
    errdefer compiled.deinit();

    compiled.dispatch = try engine.dispatch.Table.build(
        compiled.arena.allocator(),
        gpa,
        compiled.patterns,
        engine.family.of(lang.family()).kind_count,
    );
    return compiled;
}

pub fn runRule(
    gpa: std.mem.Allocator,
    compiled: *const engine.rule.CompiledRule,
    lang: engine.language.Name,
    source: []const u8,
    path: ?[]const u8,
) ![]engine.diagnostic.Diagnostic {
    var t = engine.test_tree.build(gpa, lang, source);
    defer t.deinit(gpa);

    var out: std.ArrayList(engine.diagnostic.Diagnostic) = .empty;
    errdefer out.deinit(gpa);
    try engine.runRule(gpa, compiled, .{
        .allocator = gpa,
        .source = source,
        .root = t.root(),
    }, lang, &.{}, path, &out);
    return out.toOwnedSlice(gpa);
}
