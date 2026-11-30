const std = @import("std");

const relativeTmpPath = @import("../fs/utils.zig").relativeTmpPath;
const TestEnv = @import("env.zig").TestEnv;

pub const Home = struct {
    tmp: std.testing.TmpDir,
    cli: TestEnv,

    pub fn init() !Home {
        var self: Home = .{ .tmp = std.testing.tmpDir(.{}), .cli = .init("") };

        errdefer self.deinit();
        var path_buf: [256]u8 = undefined;
        try self.cli.environ.put("XDG_CONFIG_HOME", try relativeTmpPath(&path_buf, &self.tmp.sub_path));

        return self;
    }

    pub fn deinit(self: *Home) void {
        self.cli.deinit();
        self.tmp.cleanup();
    }

    pub fn read(self: *Home, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, sub_path, self.cli.arena.allocator(), .limited(8 * 1024));
    }
};
