const std = @import("std");

const lint = @import("engine");
const config = @import("../../sources/config.zig");

pub fn parseConfig(source: []const u8) !config.Config {
    var diag: config.Diagnostic = .{};
    return config.parse(std.testing.allocator, source, &diag);
}

pub fn selectionRules(allocator: std.mem.Allocator) !lint.RuleSet {
    var set: lint.RuleSet = .{ .allocator = allocator };
    errdefer set.deinit();

    try set.append(.ts, .{ .id = "no-console", .source = "((call_expression) @match)" });
    try set.append(.ts, .{ .id = "no-any", .source = "((type_annotation) @match)" });
    try set.append(.tsx, .{ .id = "no-any", .source = "((type_annotation) @match)" });
    try set.append(.tsx, .{ .id = "no-console", .source = "((call_expression) @match)" });
    try set.append(.go, .{ .id = "no-swallowed-errors", .source = "((short_var_declaration) @match)" });

    return set;
}
