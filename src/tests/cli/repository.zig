const std = @import("std");

const runGit = @import("../git/utils.zig").runGit;

const TreeFile = struct {
    path: []const u8,
    data: []const u8,
};

pub fn commitTree(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, files: []const TreeFile) !void {
    for (files) |file| {
        if (std.mem.lastIndexOfScalar(u8, file.path, '/')) |idx| {
            try dir.createDirPath(io, file.path[0..idx]);
        }
        try dir.writeFile(io, .{ .sub_path = file.path, .data = file.data });
    }
    try runGit(gpa, io, dir, &.{ "git", "init", "-q" });
    try runGit(gpa, io, dir, &.{ "git", "add", "." });
    try runGit(gpa, io, dir, &.{
        "git",                  "-c",                   "user.name=kata",
        "-c",                   "user.email=kata@test", "-c",
        "commit.gpgsign=false", "commit",               "-q",
        "-m",                   "base",
    });
}
