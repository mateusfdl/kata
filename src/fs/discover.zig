const std = @import("std");

const paths = @import("path");

pub const project_dir_name = ".kata";

pub fn findProjectRoot(
    io: std.Io,
    arena: std.mem.Allocator,
    start_path: []const u8,
) !?[]const u8 {
    var candidate = try startDir(io, arena, start_path);
    while (true) {
        const marker = try paths.join(arena, candidate, project_dir_name);
        if (try isDirectory(io, marker)) return candidate;
        candidate = std.fs.path.dirname(candidate) orelse return null;
    }
}

fn startDir(io: std.Io, arena: std.mem.Allocator, start_path: []const u8) ![]const u8 {
    const absolute = try absolutize(io, arena, start_path);
    if (try isDirectory(io, absolute)) return absolute;

    return std.fs.path.dirname(absolute) orelse absolute;
}

fn absolutize(io: std.Io, arena: std.mem.Allocator, start_path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(start_path)) return std.fs.path.resolve(arena, &.{start_path});
    const cwd = try std.process.currentPathAlloc(io, arena);

    return std.fs.path.resolve(arena, &.{ cwd, start_path });
}

pub fn isDirectory(io: std.Io, path: []const u8) !bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return false,
        else => return err,
    };
    dir.close(io);

    return true;
}

test "discover: finds root from a file nested below .kata" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata/rules");
    try project.tmp.dir.createDirPath(io, "proj/internal/scanner");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/internal/scanner/main.go", .data = "package scanner\n" });

    const found = try findProjectRoot(io, project.arena.allocator(), try project.path("proj/internal/scanner/main.go"));
    try std.testing.expectEqualStrings(try project.absolutePath("proj"), found.?);
}

test "discover: starting directory containing .kata is its own root" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata");

    const found = try findProjectRoot(io, project.arena.allocator(), try project.path("proj"));
    try std.testing.expectEqualStrings(try project.absolutePath("proj"), found.?);
}

test "discover: nearest .kata wins over an outer project" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "outer/.kata");
    try project.tmp.dir.createDirPath(io, "outer/inner/.kata");
    try project.tmp.dir.createDirPath(io, "outer/inner/pkg");

    const found = try findProjectRoot(io, project.arena.allocator(), try project.path("outer/inner/pkg"));
    try std.testing.expectEqualStrings(try project.absolutePath("outer/inner"), found.?);
}

test "discover: nonexistent start path resolves from its parent directory" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata");
    try project.tmp.dir.createDirPath(io, "proj/pkg");

    const found = try findProjectRoot(io, project.arena.allocator(), try project.path("proj/pkg/new_file.go"));
    try std.testing.expectEqualStrings(try project.absolutePath("proj"), found.?);
}

test "discover: start path inside the .kata directory itself finds the root" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata/rules/go");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/go/no-panic.kata", .data = "rule no-panic {}\n" });

    const found = try findProjectRoot(io, project.arena.allocator(), try project.path("proj/.kata/rules/go/no-panic.kata"));
    try std.testing.expectEqualStrings(try project.absolutePath("proj"), found.?);
}

test "discover: a plain file named .kata is not a project marker" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "outer/.kata");
    try project.tmp.dir.createDirPath(io, "outer/proj/pkg");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "outer/proj/.kata", .data = "not a directory\n" });

    const found = try findProjectRoot(io, project.arena.allocator(), try project.path("outer/proj/pkg"));
    try std.testing.expectEqualStrings(try project.absolutePath("outer"), found.?);
}

test "discover: no .kata up to the filesystem root returns null" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const found = try findProjectRoot(io, arena.allocator(), "/kata-discover-test-absent/pkg/main.go");
    try std.testing.expectEqual(@as(?[]const u8, null), found);
}
