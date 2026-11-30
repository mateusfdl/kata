const std = @import("std");

const source = @import("../../fs/source.zig");
const utils = @import("utils.zig");

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn expectVisited(tmp: *std.testing.TmpDir, expected: []const []const u8) !void {
    try expectVisitedUnder(tmp, "", expected);
}

pub fn expectVisitedUnder(tmp: *std.testing.TmpDir, sub: []const u8, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var path_buf: [256]u8 = undefined;
    const root = try utils.relativeTmpPath(&path_buf, &tmp.sub_path);
    const target = try std.fs.path.join(gpa, &.{ root, sub });
    defer gpa.free(target);

    try expectPaths(gpa, target, expected);
}

pub fn expectPaths(allocator: std.mem.Allocator, target: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const temp = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;

    var walker = try source.Walker.open(std.testing.io, allocator, target);
    defer walker.deinit();

    while (try walker.next()) |file| {
        try paths.append(temp, try temp.dupe(u8, file.path));
    }

    try std.testing.expectEqual(expected.len, paths.items.len);
    std.mem.sort([]const u8, paths.items, {}, pathLessThan);

    for (expected, paths.items) |sub, actual| {
        const path = try std.fs.path.join(temp, &.{ target, sub });
        try std.testing.expectEqualStrings(path, actual);
    }
}
