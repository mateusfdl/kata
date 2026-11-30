const std = @import("std");

pub const TmpProject = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    pub fn init() !*TmpProject {
        const gpa = std.testing.allocator;
        const self = try gpa.create(TmpProject);
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(gpa),
            .root = undefined,
        };
        errdefer self.deinit();

        var rel_buf: [256]u8 = undefined;

        const rel = try relativeTmpPath(&rel_buf, &self.tmp.sub_path);
        self.root = try self.arena.allocator().dupe(u8, rel);

        return self;
    }

    pub fn deinit(self: *TmpProject) void {
        const gpa = std.testing.allocator;

        self.tmp.cleanup();
        self.arena.deinit();

        gpa.destroy(self);
    }

    pub fn path(self: *TmpProject, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{s}/{s}", .{ self.root, sub });
    }

    pub fn absolutePath(self: *TmpProject, sub: []const u8) ![]const u8 {
        const arena = self.arena.allocator();
        const cwd = try std.process.currentPathAlloc(std.testing.io, arena);

        return std.fs.path.resolve(arena, &.{ cwd, self.root, sub });
    }
};

pub fn relativeTmpPath(buf: []u8, sub_path: []const u8) ![]u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{sub_path});
}
