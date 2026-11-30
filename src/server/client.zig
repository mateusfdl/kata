const std = @import("std");

const protocol = @import("protocol.zig");
const linting = @import("linting.zig");
const diagnostic = @import("engine").diagnostic;

const buffer_size: usize = 4096;

/// remote failure or malformed output leaves the caller free to lint locally.
pub fn lint(io: std.Io, arena: std.mem.Allocator, socket_path: []const u8, input: linting.Input) ?diagnostic.Report {
    const response = request(io, arena, socket_path, protocol.Request.fromInput(input)) orelse return null;
    return response.lintReport() catch null;
}

pub fn exchange(
    arena: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    req: protocol.Request,
) !protocol.Response {
    try protocol.encode(arena, writer, req);

    const parsed = try protocol.decode(protocol.Response, arena, reader);

    return parsed.value;
}

pub fn request(
    io: std.Io,
    arena: std.mem.Allocator,
    socket_path: []const u8,
    req: protocol.Request,
) ?protocol.Response {
    const address = std.Io.net.UnixAddress.init(socket_path) catch return null;
    const stream = address.connect(io) catch return null;
    defer stream.close(io);

    var read_buf: [buffer_size]u8 = undefined;
    var write_buf: [buffer_size]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);

    const resp = exchange(arena, &reader.interface, &writer.interface, req) catch return null;
    if (resp.status != .ok) return null;

    return resp;
}

test "client: exchange sends the request frame and decodes the reply" {
    const frame = @import("../tests/server/connection.zig").frame;

    const request_body = "{\"shutdown\":false,\"language\":\"ts\",\"filename\":\"a.ts\",\"source\":\"const x = 1;\"}";

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const reply = try frame(gpa, protocol.Response{
        .status = .ok,
        .report = .{ .language = "ts", .diagnostics = &.{}, .clean = true },
    });
    defer gpa.free(reply);

    var reader: std.Io.Reader = .fixed(reply);
    var sent: std.Io.Writer.Allocating = .init(gpa);
    defer sent.deinit();

    const resp = try exchange(arena.allocator(), &reader, &sent.writer, .{
        .language = "ts",
        .filename = "a.ts",
        .source = "const x = 1;",
    });

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    try std.testing.expectEqualStrings("ts", resp.report.?.language);
    try std.testing.expect(resp.report.?.clean);
    try std.testing.expectEqual(@as(usize, 0), resp.report.?.diagnostics.len);
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n{s}", .{ request_body.len, request_body }),
        sent.written(),
    );
}

test "client: exchange fails on a truncated reply" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var reader: std.Io.Reader = .fixed("Content-Length: 99\r\n\r\n{}");
    var sent: std.Io.Writer.Allocating = .init(gpa);
    defer sent.deinit();

    try std.testing.expectError(error.EndOfStream, exchange(arena.allocator(), &reader, &sent.writer, .{
        .language = "ts",
        .source = "x",
    }));
}

test "client: request returns null when no daemon listens" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    const socket_path = try project.path("absent.sock");

    const resp = request(std.testing.io, arena.allocator(), socket_path, .{
        .language = "ts",
        .source = "const x = 1;",
    });

    try std.testing.expectEqual(@as(?protocol.Response, null), resp);
}
