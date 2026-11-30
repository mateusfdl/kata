const std = @import("std");

const diagnostic = @import("engine").diagnostic;

pub fn sample(arena: std.mem.Allocator, message: []const u8) ![]diagnostic.Diagnostic {
    const context = try arena.alloc(diagnostic.Context, 1);
    context[0] = .{
        .kind = .method,
        .name = try arena.dupe(u8, "render"),
        .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 3, .column = 1 } },
    };

    const suggestions = try arena.alloc(diagnostic.Suggestion, 1);
    suggestions[0] = .{
        .label = try arena.dupe(u8, "use unknown"),
        .range = .{ .start = .{ .line = 1, .column = 4 }, .end = .{ .line = 1, .column = 7 } },
        .replacement = try arena.dupe(u8, "unknown"),
    };

    const out = try arena.alloc(diagnostic.Diagnostic, 1);
    out[0] = .{
        .rule_id = try arena.dupe(u8, "no-as-any"),
        .language = try arena.dupe(u8, "ts"),
        .message = try arena.dupe(u8, message),
        .range = .{ .start = .{ .line = 1, .column = 4 }, .end = .{ .line = 1, .column = 7 } },
        .fingerprint = try arena.dupe(u8, "abc123"),
        .context = context,
        .fix = .{
            .range = .{ .start = .{ .line = 1, .column = 4 }, .end = .{ .line = 1, .column = 7 } },
            .replacement = try arena.dupe(u8, "unknown"),
            .safety = .safe,
        },
        .suggestions = suggestions,
    };

    return out;
}
