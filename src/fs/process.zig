const std = @import("std");

pub fn spawnDetached(io: std.Io, argv: []const []const u8) void {
    _ = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return;
}

pub fn selfPath(io: std.Io, buf: []u8) ![]const u8 {
    const n = try std.process.executablePath(io, buf);

    return buf[0..n];
}

test "process: spawnDetached runs the command without waiting for it" {
    const relativeTmpPath = @import("../tests/fs/utils.zig").relativeTmpPath;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [256]u8 = undefined;
    const dir = try relativeTmpPath(&path_buf, &tmp.sub_path);
    const command = try std.fmt.allocPrint(gpa, "touch {s}/spawned", .{dir});
    defer gpa.free(command);

    spawnDetached(io, &.{ "/bin/sh", "-c", command });

    var waited: usize = 0;
    while (waited < 200) : (waited += 1) {
        if (tmp.dir.statFile(io, "spawned", .{})) |_| break else |_| {}
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }

    _ = try tmp.dir.statFile(io, "spawned", .{});
}

test "process: spawnDetached swallows a missing executable" {
    spawnDetached(std.testing.io, &.{"/nonexistent/kata-does-not-exist"});
}
