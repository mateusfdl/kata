const std = @import("std");

const paths = @import("path");

pub const ignore = @import("ignore.zig");
pub const FileWalker = @import("file_walker.zig");

const max_control_bytes: usize = std.fs.max_path_bytes + 1;

pub fn findRoot(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !?[]const u8 {
    var root: []const u8 = path;
    while (true) {
        const marker = try paths.join(gpa, root, ".git");
        defer gpa.free(marker);

        if (std.Io.Dir.cwd().statFile(io, marker, .{})) |_| return root else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return err,
        }

        root = std.fs.path.dirname(root) orelse return null;
    }
}

pub fn verifyRef(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, ref: []const u8) !void {
    const spec = try std.fmt.allocPrint(gpa, "{s}^{{commit}}", .{ref});
    defer gpa.free(spec);

    const result = try run(io, gpa, dir, &.{ "git", "rev-parse", "--verify", "--quiet", spec }, max_control_bytes);
    gpa.free(result.stdout);
    gpa.free(result.stderr);

    const code = exitCode(result.term) orelse return error.UnknownRef;
    if (code == 0) return;
    if (code == 1) return error.UnknownRef;

    return error.NotAWorkTree;
}

pub fn repoPrefix(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    const result = try run(io, gpa, dir, &.{ "git", "rev-parse", "--show-prefix" }, max_control_bytes);
    gpa.free(result.stderr);

    if ((exitCode(result.term) orelse 1) != 0) {
        gpa.free(result.stdout);
        return error.NotAWorkTree;
    }

    defer gpa.free(result.stdout);

    return gpa.dupe(u8, std.mem.trimEnd(u8, result.stdout, "\n"));
}

pub fn showFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    ref: []const u8,
    repo_path: []const u8,
    limit: usize,
) !?[]u8 {
    const spec = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ ref, repo_path });
    defer gpa.free(spec);

    const result = run(io, gpa, dir, &.{ "git", "show", spec }, limit) catch |err| switch (err) {
        error.StreamTooLong => return null,

        else => return err,
    };
    gpa.free(result.stderr);

    if ((exitCode(result.term) orelse 1) != 0) {
        gpa.free(result.stdout);
        return null;
    }

    return result.stdout;
}

pub fn listFiles(
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    ref: []const u8,
    repo_path: []const u8,
    limit: usize,
) !?[]u8 {
    const result = try run(io, gpa, dir, &.{ "git", "ls-tree", "-r", "--name-only", ref, "--", repo_path }, limit);
    gpa.free(result.stderr);

    if ((exitCode(result.term) orelse 1) != 0) {
        gpa.free(result.stdout);
        return null;
    }

    return result.stdout;
}

fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    argv: []const []const u8,
    limit: usize,
) !std.process.RunResult {
    return std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(limit),
    });
}

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |code| code,

        else => null,
    };
}

comptime {
    std.testing.refAllDecls(@This());
}

test "git: showFile returns content committed at the ref" {
    const initRepoWithCommit = @import("git-test-utils").initRepoWithCommit;

    const test_limit: usize = 64 * 1024;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initRepoWithCommit(gpa, io, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const changed = 2;\n" });

    const content = try showFile(io, gpa, tmp.dir, "HEAD", "a.ts", test_limit) orelse return error.TestUnexpectedResult;
    defer gpa.free(content);

    try std.testing.expectEqualStrings("const a = 1;\n", content);
}

test "git: showFile returns null for a path absent at the ref" {
    const initRepoWithCommit = @import("git-test-utils").initRepoWithCommit;

    const test_limit: usize = 64 * 1024;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initRepoWithCommit(gpa, io, &tmp);

    const content = try showFile(io, gpa, tmp.dir, "HEAD", "missing.ts", test_limit);

    try std.testing.expectEqual(@as(?[]u8, null), content);
}

test "git: listFiles returns the ls-tree name list as one buffer" {
    const initRepoWithCommit = @import("git-test-utils").initRepoWithCommit;

    const test_limit: usize = 64 * 1024;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initRepoWithCommit(gpa, io, &tmp);

    const listing = (try listFiles(io, gpa, tmp.dir, "HEAD", ".", test_limit)) orelse return error.TestUnexpectedResult;
    defer gpa.free(listing);

    try std.testing.expectEqualStrings("a.ts\n", listing);
}

test "git: listFiles returns null outside a work tree" {
    const runGit = @import("git-test-utils").runGit;

    const test_limit: usize = 64 * 1024;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try runGit(gpa, io, tmp.dir, &.{ "git", "--version" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: /nonexistent\n" });

    try std.testing.expectEqual(@as(?[]u8, null), try listFiles(io, gpa, tmp.dir, "HEAD", ".", test_limit));
}

test "git: verifyRef accepts a commit ref and rejects garbage" {
    const initRepoWithCommit = @import("git-test-utils").initRepoWithCommit;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initRepoWithCommit(gpa, io, &tmp);

    try verifyRef(io, gpa, tmp.dir, "HEAD");
    try std.testing.expectError(error.UnknownRef, verifyRef(io, gpa, tmp.dir, "no-such-ref"));
}

test "git: repoPrefix is empty at the root and the relative dir inside" {
    const initRepoWithCommit = @import("git-test-utils").initRepoWithCommit;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initRepoWithCommit(gpa, io, &tmp);
    try tmp.dir.createDirPath(io, "sub");

    const root_prefix = try repoPrefix(io, gpa, tmp.dir);
    defer gpa.free(root_prefix);
    try std.testing.expectEqualStrings("", root_prefix);

    const sub = try tmp.dir.openDir(io, "sub", .{});
    defer sub.close(io);
    const sub_prefix = try repoPrefix(io, gpa, sub);
    defer gpa.free(sub_prefix);
    try std.testing.expectEqualStrings("sub/", sub_prefix);
}

test "git: findRoot returns the directory holding a .git dir" {
    const relativeTmpPath = @import("fs-test-utils").relativeTmpPath;

    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "sub/inner");

    var path_buf: [256]u8 = undefined;
    const tmp_rel = try relativeTmpPath(&path_buf, &tmp.sub_path);
    var sub_buf: [256]u8 = undefined;
    const nested = try std.fmt.bufPrint(&sub_buf, "{s}/sub/inner", .{tmp_rel});

    const root = (try findRoot(io, arena.allocator(), nested)) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings(tmp_rel, root);
}

test "git: findRoot accepts a .git gitdir file" {
    const relativeTmpPath = @import("fs-test-utils").relativeTmpPath;

    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: /elsewhere\n" });

    var path_buf: [256]u8 = undefined;
    const tmp_rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    const root = (try findRoot(io, arena.allocator(), tmp_rel)) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings(tmp_rel, root);
}

test "git: a broken marker lookup does not select the enclosing repository" {
    const TmpProject = @import("fs-test-utils").TmpProject;

    const project = try TmpProject.init();
    defer project.deinit();
    const io = std.testing.io;

    try project.tmp.dir.createDirPath(io, ".git");
    try project.tmp.dir.createDirPath(io, "nested");
    try project.tmp.dir.symLink(io, ".git", "nested/.git", .{});

    const nested = try project.path("nested");
    try std.testing.expectError(error.SymLinkLoop, findRoot(io, project.arena.allocator(), nested));
}

test "git: findRoot returns null when no ancestor has .git" {
    const relativeTmpPath = @import("fs-test-utils").relativeTmpPath;

    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [256]u8 = undefined;
    const tmp_rel = try relativeTmpPath(&path_buf, &tmp.sub_path);

    try std.testing.expectEqual(@as(?[]const u8, null), try findRoot(io, arena.allocator(), tmp_rel));
}

test "git: outside a work tree errors NotAWorkTree" {
    const runGit = @import("git-test-utils").runGit;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try runGit(gpa, io, tmp.dir, &.{ "git", "--version" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: /nonexistent\n" });

    try std.testing.expectError(error.NotAWorkTree, verifyRef(io, gpa, tmp.dir, "HEAD"));
    try std.testing.expectError(error.NotAWorkTree, repoPrefix(io, gpa, tmp.dir));
}
