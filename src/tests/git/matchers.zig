const std = @import("std");

const gitignore = @import("git").ignore;

const Expected = struct {
    negated: bool = false,
    dir_only: bool = false,
    anchored: bool = false,
    segments: []const []const u8,
};

pub fn expectPattern(arena: std.mem.Allocator, line: []const u8, expected: Expected) !void {
    const pattern = (try gitignore.Pattern.parse(arena, line)) orelse return error.TestExpectedPattern;
    try std.testing.expectEqual(expected.negated, pattern.negated);
    try std.testing.expectEqual(expected.dir_only, pattern.dir_only);
    try std.testing.expectEqual(expected.anchored, pattern.anchored);
    try std.testing.expectEqual(expected.segments.len, pattern.segments.len);
    for (expected.segments, pattern.segments) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

pub fn expectNoPattern(arena: std.mem.Allocator, line: []const u8) !void {
    try std.testing.expect((try gitignore.Pattern.parse(arena, line)) == null);
}

pub fn expectMatches(arena: std.mem.Allocator, line: []const u8, path: []const u8, is_dir: bool, want: bool) !void {
    const pattern = (try gitignore.Pattern.parse(arena, line)) orelse return error.TestExpectedPattern;
    try std.testing.expectEqual(want, pattern.matches(path, is_dir));
}

pub fn expectVerdict(scope: gitignore.Rules, path: []const u8, is_dir: bool, want: ?gitignore.Verdict) !void {
    try std.testing.expectEqual(want, scope.match(path, is_dir));
}
