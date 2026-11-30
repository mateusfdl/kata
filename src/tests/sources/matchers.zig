const std = @import("std");

const lint = @import("engine");
const config = @import("../../sources/config.zig");

pub fn expectParseError(source: []const u8, expected: config.ParseError, line: u32) !void {
    var diag: config.Diagnostic = .{};
    try std.testing.expectError(expected, config.parse(std.testing.allocator, source, &diag));
    try std.testing.expectEqual(line, diag.line);
}

pub fn hasRule(rules: []const lint.rule.RawRule, id: []const u8) bool {
    for (rules) |rule| {
        if (std.mem.eql(u8, rule.id, id)) return true;
    }
    return false;
}
