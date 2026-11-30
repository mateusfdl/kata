const std = @import("std");

const file = @import("file.zig");
const FileWalker = @import("file_walker.zig");
const language = @import("engine").language;

pub const max_file_bytes: usize = 4 * 1024 * 1024;

pub const File = struct {
    path: []const u8,
    language: language.Name,
    source: []const u8,
};

pub const Walker = struct {
    files: FileWalker,
    scratch: std.heap.ArenaAllocator,
    target: []const u8,

    pub fn open(io: std.Io, gpa: std.mem.Allocator, target: []const u8) !Walker {
        const path = try gpa.dupe(u8, target);
        errdefer gpa.free(path);

        return .{
            .files = try FileWalker.open(io, gpa, target),
            .scratch = .init(gpa),
            .target = path,
        };
    }

    pub fn deinit(self: *Walker) void {
        self.files.gpa.free(self.target);
        self.scratch.deinit();
        self.files.deinit();
    }

    pub fn next(self: *Walker) !?File {
        while (try self.files.next()) |entry| {
            const lang = languageOf(entry.basename) orelse continue;
            _ = self.scratch.reset(.retain_capacity);
            const temp = self.scratch.allocator();
            const bytes = try readSourceEntry(self.files.io, temp, entry) orelse continue;

            return .{
                .path = try indexPath(temp, self.target, entry.path),
                .language = lang,
                .source = bytes,
            };
        }
        return null;
    }
};

pub fn read(io: std.Io, allocator: std.mem.Allocator, file_path: []const u8) ![]u8 {
    return file.readAlloc(io, allocator, file_path, max_file_bytes);
}

pub fn statTarget(io: std.Io, path: []const u8) !std.Io.File.Stat {
    return file.stat(io, path);
}

pub fn write(io: std.Io, file_path: []const u8, contents: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = contents });
}

pub fn indexPath(gpa: std.mem.Allocator, target: []const u8, sub_path: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ targetBase(target), sub_path });
}

pub fn languageOf(name: []const u8) ?language.Name {
    return switch (language.resolve("", name)) {
        .ok => |n| n,
        else => null,
    };
}

fn readSourceEntry(io: std.Io, allocator: std.mem.Allocator, entry: std.Io.Dir.Walker.Entry) !?[]const u8 {
    return entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.AccessDenied, error.PermissionDenied, error.StreamTooLong => null,
        else => err,
    };
}

fn targetBase(target: []const u8) []const u8 {
    var parts = std.fs.path.componentIterator(target);
    const last = parts.last() orelse return parts.root() orelse "";
    if (std.mem.eql(u8, last.path, ".")) return "";
    if (std.mem.startsWith(u8, last.path, "./")) return std.mem.trimStart(u8, last.path[2..], "/");

    return last.path;
}

test "walk: an oversized gitignore fails the walk at any scope" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "pkg/app");
    const ignore = try tmp.dir.createFile(io, "pkg/.gitignore", .{});
    defer ignore.close(io);
    try ignore.setLength(io, 1024 * 1024 + 1);

    for ([_][]const u8{ "", "pkg", "pkg/app" }) |target| {
        try std.testing.expectError(error.StreamTooLong, matchers.expectVisitedUnder(&tmp, target, &.{}));
    }
}

test "walk: a symlinked gitignore cannot hide sources at any scope" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "pkg/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "patterns", .data = "*.go\n" });
    try tmp.dir.symLink(io, "../patterns", "pkg/.gitignore", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/app/main.go", .data = "package main" });

    try matchers.expectVisited(&tmp, &.{"pkg/app/main.go"});
    try matchers.expectVisitedUnder(&tmp, "pkg", &.{"app/main.go"});
    try matchers.expectVisitedUnder(&tmp, "pkg/app", &.{"main.go"});
}

test "walk: source allocation failures reach the caller" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const matchers = @import("../tests/fs/matchers.zig");

    const project = try TmpProject.init();
    defer project.deinit();

    const io = std.testing.io;
    try project.tmp.dir.createDirPath(io, ".git");
    try project.tmp.dir.createDirPath(io, "src");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "*.tmp\n" });
    const go_file = try project.tmp.dir.createFile(io, "src/main.go", .{});
    defer go_file.close(io);
    try go_file.setLength(io, 64 * 1024);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, matchers.expectPaths, .{ project.root, &.{"src/main.go"} });
}

test "walk: an oversized source file does not hide its neighbors" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const large_file = try tmp.dir.createFile(io, "large.go", .{});
    defer large_file.close(io);
    try large_file.setLength(io, max_file_bytes + 1);
    try tmp.dir.writeFile(io, .{ .sub_path = "main.go", .data = "package main" });

    try matchers.expectVisited(&tmp, &.{"main.go"});
}

test "walk: stopping after the first file closes its directory" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.createDirPath(io, "src/nested");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "src/nested/main.go", .data = "package main" });

    const expected = try project.path("src/nested/main.go");
    {
        var walker = try Walker.open(io, std.testing.allocator, project.root);
        defer walker.deinit();

        const first = try walker.next() orelse return error.TestExpectedFile;
        try std.testing.expectEqual(language.Name.go, first.language);
        try std.testing.expectEqualStrings("package main", first.source);
        try std.testing.expectEqualStrings(expected, first.path);
    }

    var descriptors = std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer descriptors.close(io);

    const nested = try project.path("src/nested");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var entries = descriptors.iterate();
    while (try entries.next(io)) |entry| {
        const len = descriptors.readLink(io, entry.name, &path_buf) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try std.testing.expectEqual(false, std.mem.endsWith(u8, path_buf[0..len], nested));
    }
}

test "walk: a negated filename does not open its unreadable excluded parent" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "generated/\n!generated/keep.ts\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.ts", .data = "" });
    try tmp.dir.createDir(io, "generated", .fromMode(0));
    defer tmp.dir.deleteDir(io, "generated") catch unreachable;

    try matchers.expectVisited(&tmp, &.{"ok.ts"});
}

test "walk: gitignore glob patterns prune directories at any depth" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "**/gen/\n" });
    try tmp.dir.createDirPath(io, "a/gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/gen/x.ts", .data = "" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/y.ts", .data = "" });

    try matchers.expectVisited(&tmp, &.{"src/y.ts"});
}

test "walk: nested gitignore overrides shallower scopes" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "gen/\n" });
    try tmp.dir.createDirPath(io, "gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "gen/a.ts", .data = "" });
    try tmp.dir.createDirPath(io, "pkg/gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/.gitignore", .data = "!gen/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/gen/b.ts", .data = "" });

    try matchers.expectVisited(&tmp, &.{"pkg/gen/b.ts"});
}

test "walk: file patterns filter with negation" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "gen/*.ts\n!gen/keep.ts\n" });
    try tmp.dir.createDirPath(io, "gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "gen/a.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gen/keep.ts", .data = "" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/ok.ts", .data = "" });

    try matchers.expectVisited(&tmp, &.{ "gen/keep.ts", "src/ok.ts" });
}

test "walk: built-in defaults apply without any gitignore" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "node_modules");
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/dep.ts", .data = "" });
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/hook.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "" });

    try matchers.expectVisited(&tmp, &.{"a.ts"});
}

test "walk: negation inside an excluded directory cannot re-include" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "a/\n!a/b/keep.ts\n" });
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/keep.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/drop.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.ts", .data = "" });

    try matchers.expectVisited(&tmp, &.{"ok.ts"});
}

test "walk: ancestor gitignore applies when walking a subdirectory" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "app/gen/\n" });
    try tmp.dir.createDirPath(io, "app/gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/gen/x.ts", .data = "" });
    try tmp.dir.createDirPath(io, "app/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/src/y.ts", .data = "" });

    try matchers.expectVisitedUnder(&tmp, "app", &.{"src/y.ts"});
}

test "walk: a directory symlink uses its target's ignore rules and keeps the caller's path" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "/src/generated.ts\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/generated.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/main.ts", .data = "" });
    try tmp.dir.symLink(io, "repo/src", "alias", .{ .is_directory = true });

    try matchers.expectVisitedUnder(&tmp, "alias", &.{"main.ts"});
}

test "walk: intermediate ancestor gitignore applies when walking a subdirectory" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "pkg/app/gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/.gitignore", .data = "gen/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/app/gen/x.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/app/ok.ts", .data = "" });

    try matchers.expectVisitedUnder(&tmp, "pkg/app", &.{"ok.ts"});
}

test "walk: deeper scope overrides ancestor patterns" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.gen.ts\n" });
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/.gitignore", .data = "!keep.gen.ts\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/a.gen.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/keep.gen.ts", .data = "" });

    try matchers.expectVisitedUnder(&tmp, "app", &.{"keep.gen.ts"});
}

test "walk: explicit subdirectory target wins over ancestor exclusion" {
    const matchers = @import("../tests/fs/matchers.zig");

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "app/\n" });
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/x.ts", .data = "" });

    try matchers.expectVisitedUnder(&tmp, "app", &.{"x.ts"});
}

test "walk: indexPath drops dot target so paths are root relative" {
    const gpa = std.testing.allocator;
    const path = try indexPath(gpa, ".", "src/domain/user.ts");
    defer gpa.free(path);
    try std.testing.expectEqualStrings("src/domain/user.ts", path);
}

test "walk: indexPath strips leading dot-slash from target" {
    const gpa = std.testing.allocator;
    const path = try indexPath(gpa, "./src", "domain/user.ts");
    defer gpa.free(path);
    try std.testing.expectEqualStrings("src/domain/user.ts", path);
}

test "walk: indexPath joins targets with trailing slash trimmed" {
    const gpa = std.testing.allocator;
    const path = try indexPath(gpa, "src/", "domain/user.ts");
    defer gpa.free(path);
    try std.testing.expectEqualStrings("src/domain/user.ts", path);
}

test "walk: indexPath preserves absolute and relative roots" {
    const gpa = std.testing.allocator;
    const Case = struct { target: []const u8, path: []const u8 };
    for ([_]Case{
        .{ .target = "/", .path = "/main.go" },
        .{ .target = ".//src", .path = "src/main.go" },
        .{ .target = "/src/lib/../", .path = "/src/lib/../main.go" },
    }) |case| {
        const path = try indexPath(gpa, case.target, "main.go");
        defer gpa.free(path);
        try std.testing.expectEqualStrings(case.path, path);
    }
}
