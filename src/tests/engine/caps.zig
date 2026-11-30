const std = @import("std");
const diagnostic = @import("../../engine/diagnostic.zig");

pub fn at(rule_id: []const u8, line: u32) diagnostic.Diagnostic {
    return .{
        .rule_id = rule_id,
        .language = "ts",
        .message = "violation",
        .range = .{ .start = .{ .line = line, .column = 0 }, .end = .{ .line = line, .column = 4 } },
    };
}

pub fn flood(arena: std.mem.Allocator, rule_id: []const u8, count: u32) ![]diagnostic.Diagnostic {
    const out = try arena.alloc(diagnostic.Diagnostic, count);
    for (out, 0..) |*d, line| d.* = at(rule_id, @intCast(line));
    return out;
}

pub fn onLine(rule_id: []const u8, message: []const u8, line: u32, column: u32) diagnostic.Diagnostic {
    return .{
        .rule_id = rule_id,
        .language = "ts",
        .message = message,
        .range = .{ .start = .{ .line = line, .column = column }, .end = .{ .line = line, .column = column + 3 } },
    };
}
