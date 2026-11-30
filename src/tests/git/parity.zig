const std = @import("std");

const gitignore = @import("git").ignore;
const fs_matchers = @import("../fs/matchers.zig");
const utils = @import("utils.zig");

const FileSpec = struct {
    path: []const u8,
    data: []const u8 = "",
};

fn buildTree(io: std.Io, tmp: *std.testing.TmpDir, files: []const FileSpec) !void {
    for (files) |f| {
        if (std.mem.lastIndexOfScalar(u8, f.path, '/')) |idx| {
            try tmp.dir.createDirPath(io, f.path[0..idx]);
        }
        try tmp.dir.writeFile(io, .{ .sub_path = f.path, .data = f.data });
    }
}

fn containsLine(haystack: []const u8, needle: []const u8) bool {
    var lines = std.mem.splitScalar(u8, haystack, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, needle)) return true;
    }

    return false;
}

fn isIgnored(scope: gitignore.Rules, path: []const u8) bool {
    var parts = std.fs.path.componentIterator(path);
    while (parts.next()) |part| {
        const is_dir = part.path.len < path.len;
        if (scope.match(part.path, is_dir) == .ignored) return true;
    }
    return false;
}

pub fn expectMatcherParity(gitignore_bytes: []const u8, files: []const FileSpec) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try buildTree(io, &tmp, files);
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = gitignore_bytes });
    try utils.runGit(gpa, io, tmp.dir, &.{ "git", "init", "-q" });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "git", "-c", "core.excludesfile=", "check-ignore" });
    for (files) |f| try argv.append(gpa, f.path);

    const result = try utils.runGitCommand(gpa, io, tmp.dir, argv.items);
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expect(result.term == .exited and result.term.exited <= 1);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scope = try gitignore.Rules.parse(arena.allocator(), gitignore_bytes);

    var git_view: std.Io.Writer.Allocating = .init(gpa);
    defer git_view.deinit();
    var kata_view: std.Io.Writer.Allocating = .init(gpa);
    defer kata_view.deinit();

    for (files) |f| {
        const git_ignored = containsLine(result.stdout, f.path);
        const kata_ignored = isIgnored(scope, f.path);
        try git_view.writer.print("{s} ignored={}\n", .{ f.path, git_ignored });
        try kata_view.writer.print("{s} ignored={}\n", .{ f.path, kata_ignored });
    }

    try std.testing.expectEqualStrings(git_view.written(), kata_view.written());
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn expectWalkerParity(files: []const FileSpec) !void {
    try expectWalkerParityUnder(files, "");
}

pub fn expectWalkerParityUnder(files: []const FileSpec, sub: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try buildTree(io, &tmp, files);
    try utils.runGit(gpa, io, tmp.dir, &.{ "git", "init", "-q" });

    const status = try utils.runGitCommand(gpa, io, tmp.dir, &.{
        "git", "-c", "core.excludesfile=", "status", "--porcelain", "-uall",
    });
    defer gpa.free(status.stdout);
    defer gpa.free(status.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, status.term);

    var git_paths: std.ArrayList([]const u8) = .empty;
    defer git_paths.deinit(gpa);
    var lines = std.mem.splitScalar(u8, status.stdout, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "?? ")) continue;
        var path = line[3..];
        if (!std.mem.endsWith(u8, path, ".ts")) continue;
        if (sub.len > 0) {
            if (!std.mem.startsWith(u8, path, sub) or path[sub.len] != '/') continue;
            path = path[sub.len + 1 ..];
        }
        try git_paths.append(gpa, path);
    }

    std.mem.sort([]const u8, git_paths.items, {}, pathLessThan);
    try fs_matchers.expectVisitedUnder(&tmp, sub, git_paths.items);
}
