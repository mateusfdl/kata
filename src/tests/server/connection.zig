const std = @import("std");

const daemon = @import("../../server/daemon.zig");
const protocol = @import("../../server/protocol.zig");

pub fn frame(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    errdefer buf.deinit();
    try protocol.encode(gpa, &buf.writer, value);

    return buf.toOwnedSlice();
}

const Reply = struct {
    bytes: []const u8,
    response: protocol.Response,
};

pub fn sendRequest(ctx: daemon.Context, arena: std.mem.Allocator, request: protocol.Request) !Reply {
    const bytes = try frame(arena, request);
    defer arena.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var output: std.Io.Writer.Allocating = .init(arena);
    defer output.deinit();

    const stop = daemon.processConnection(std.testing.allocator, ctx, &reader, &output.writer);
    try std.testing.expectEqual(false, stop);

    var response_reader: std.Io.Reader = .fixed(output.written());
    const response = try protocol.decode(protocol.Response, arena, &response_reader);
    return .{ .bytes = try output.toOwnedSlice(), .response = response.value };
}
