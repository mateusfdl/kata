const std = @import("std");

pub fn initRepoWithCommit(gpa: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !void {
    try tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const a = 1;\n" });
    try runGit(gpa, io, tmp.dir, &.{ "git", "init", "-q" });
    try runGit(gpa, io, tmp.dir, &.{ "git", "add", "." });
    try runGit(gpa, io, tmp.dir, &.{
        "git",                  "-c",                   "user.name=kata",
        "-c",                   "user.email=kata@test", "-c",
        "commit.gpgsign=false", "commit",               "-q",
        "-m",                   "base",
    });
}

pub fn runGit(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, argv: []const []const u8) !void {
    const result = try runGitCommand(gpa, io, dir, argv);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

pub fn runGitCommand(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    argv: []const []const u8,
) !std.process.RunResult {
    return std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = dir } }) catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,

        else => err,
    };
}
