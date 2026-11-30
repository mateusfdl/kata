const std = @import("std");

const fs = @import("../fs.zig");
const lint = @import("engine");
const linting = @import("linting.zig");
const protocol = @import("protocol.zig");

const diagnostic = lint.diagnostic;

pub const Context = linting.Context;

pub fn buildIndex(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: []const u8,
    state: *lint.Project,
) !void {
    var walker = try fs.source.Walker.open(io, gpa, root);
    defer walker.deinit();

    while (try walker.next()) |file| {
        if (try fs.rules.isFixturePath(io, file.path)) continue;
        try state.replace(file.source, file.language, file.path);
    }
}

pub fn binaryMtime(io: std.Io) !i64 {
    return fs.file.executableMtime(io);
}

pub fn sweepStaleSockets(io: std.Io, gpa: std.mem.Allocator, socket_path: []const u8) void {
    const dir_path = std.fs.path.dirname(socket_path) orelse return;
    const current = std.fs.path.basename(socket_path);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const stale = collectStaleSocketNames(io, arena.allocator(), dir_path, current) catch return;

    for (stale) |name| {
        var path_buf: [fs.socket.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir_path, name }) catch continue;
        if (shutdownLiveSocket(arena.allocator(), path)) continue;

        deleteStaleSocket(io, dir_path, name);
    }
}

fn collectStaleSocketNames(
    io: std.Io,
    arena: std.mem.Allocator,
    dir_path: []const u8,
    current: []const u8,
) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!isStaleSocketName(entry.name, current)) continue;

        try out.append(arena, try arena.dupe(u8, entry.name));
    }

    return out.toOwnedSlice(arena);
}

fn isStaleSocketName(name: []const u8, current: []const u8) bool {
    if (std.mem.eql(u8, name, current)) return false;
    if (std.mem.eql(u8, name, "kata.sock")) return true;

    return std.mem.startsWith(u8, name, "kata-") and std.mem.endsWith(u8, name, ".sock");
}

const legacy_shutdown_body = "{\"binary_mtime\":0,\"shutdown\":true}";

fn shutdownLiveSocket(gpa: std.mem.Allocator, path: []const u8) bool {
    const linux = std.os.linux;

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return false;
    @memcpy(addr.path[0..path.len], path);

    const socket_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(socket_rc) != .SUCCESS) return false;
    const fd: i32 = @intCast(socket_rc);
    defer _ = linux.close(fd);

    const connect_rc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
    if (linux.errno(connect_rc) != .SUCCESS) return false;

    var frame: std.Io.Writer.Allocating = .init(gpa);
    defer frame.deinit();
    protocol.writeFrame(&frame.writer, legacy_shutdown_body) catch return true;
    _ = linux.write(fd, frame.written().ptr, frame.written().len);

    return true;
}

fn deleteStaleSocket(io: std.Io, dir_path: []const u8, name: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    dir.deleteFile(io, name) catch {};
}

pub fn serve(
    gpa: std.mem.Allocator,
    ctx: Context,
    socket_path: []const u8,
) !void {
    const io = ctx.io;
    sweepStaleSockets(io, gpa, socket_path);
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var server = try bind(io, address, socket_path);
    defer server.deinit(io);
    defer fs.socket.deleteAbsolute(io, socket_path);
    fs.socket.installTeardown(socket_path);

    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.WouldBlock => continue,
            else => return err,
        };
        defer stream.close(io);

        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);

        if (processConnection(gpa, ctx, &reader.interface, &writer.interface)) break;
    }
}

fn bind(
    io: std.Io,
    address: std.Io.net.UnixAddress,
    socket_path: []const u8,
) !std.Io.net.Server {
    return address.listen(io, .{}) catch |err| switch (err) {
        error.AddressInUse => {
            if (address.connect(io)) |live| {
                live.close(io);
                return error.AlreadyRunning;
            } else |_| {}

            fs.socket.deleteAbsolute(io, socket_path);

            return address.listen(io, .{});
        },
        else => err,
    };
}

pub fn processConnection(
    gpa: std.mem.Allocator,
    ctx: Context,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
) bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = protocol.decode(protocol.Request, a, reader) catch {
        sendBestEffort(a, writer, reply(.fail, null, "malformed request"));
        return false;
    };

    if (parsed.value.shutdown) {
        sendBestEffort(a, writer, reply(.ok, null, "shutting down"));

        return true;
    }

    sendBestEffort(a, writer, handle(ctx, a, parsed.value));

    return false;
}

fn sendBestEffort(a: std.mem.Allocator, writer: *std.Io.Writer, resp: protocol.Response) void {
    protocol.encode(a, writer, resp) catch {};
}

/// The wire adapter validates optional request fields before entering the lint pipeline.
pub fn handle(ctx: Context, arena: std.mem.Allocator, req: protocol.Request) protocol.Response {
    const input = req.lintInput() catch |err| return reply(.fail, null, switch (err) {
        error.MissingLanguage => "missing language or filename",
        error.UnsupportedLanguage => "unsupported language",
        error.MissingSource => "missing source",
        error.UnexpectedShutdown => "unexpected shutdown request",
    });
    const report = linting.run(ctx, arena, input) catch |err|
        return reply(.fail, null, linting.failureMessage(err));
    return reply(.ok, report, null);
}

fn reply(
    status: protocol.Status,
    report: ?diagnostic.Report,
    message: ?[]const u8,
) protocol.Response {
    return .{
        .status = status,
        .report = report,
        .message = message,
    };
}

test "daemon: clean source replies ok with an empty report" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const resp = handle(fixtures.context(fixture), arena.allocator(), .{
        .language = "ts",
        .source = "const x: string = \"ok\";",
    });

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    try std.testing.expectEqual(@as(?[]const u8, null), resp.message);
    const report = resp.report.?;
    try std.testing.expectEqualStrings("ts", report.language);
    try std.testing.expect(report.clean);
    try std.testing.expectEqual(@as(usize, 0), report.diagnostics.len);
}

test "daemon: violation replies ok with a populated report" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const resp = handle(fixtures.context(fixture), arena.allocator(), .{
        .language = "ts",
        .source = "const x = (foo[0] as any).bar;",
    });

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    const report = resp.report.?;
    try std.testing.expectEqualStrings("ts", report.language);
    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);

    const d = report.diagnostics[0];
    try std.testing.expectEqualStrings("no-as-any", d.rule_id);
    try std.testing.expectEqualStrings("ts", d.language);
    try std.testing.expectEqualStrings("as any is not allowed", d.message);
    try std.testing.expectEqual(@as(u32, 0), d.range.start.line);
    try std.testing.expectEqual(@as(u32, 11), d.range.start.column);
    try std.testing.expectEqual(@as(u32, 0), d.range.end.line);
    try std.testing.expectEqual(@as(u32, 24), d.range.end.column);
    try std.testing.expectEqualStrings("f8442f8df97b699227020f1ca99a3d34007e51a6f4a3934089158471a8f2963b", d.fingerprint);
}

test "daemon: a missing source replies fail" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const resp = handle(fixtures.context(fixture), arena.allocator(), .{
        .language = "ts",
    });

    try std.testing.expectEqual(protocol.Status.fail, resp.status);
    try std.testing.expectEqualStrings("missing source", resp.message.?);
}

test "daemon: an unsupported language replies fail" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const resp = handle(fixtures.context(fixture), arena.allocator(), .{
        .language = "python",
        .source = "print('hi')",
    });

    try std.testing.expectEqual(protocol.Status.fail, resp.status);
    try std.testing.expectEqualStrings("unsupported language", resp.message.?);
}

test "daemon: processConnection frames a lint response and keeps serving" {
    const frame = @import("../tests/server/connection.zig").frame;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const request_bytes = try frame(gpa, protocol.Request{
        .language = "ts",
        .source = "const x = (foo[0] as any).bar;",
    });
    defer gpa.free(request_bytes);

    var reader: std.Io.Reader = .fixed(request_bytes);
    var response_buf: std.Io.Writer.Allocating = .init(gpa);
    defer response_buf.deinit();

    const stop = processConnection(gpa, fixtures.context(fixture), &reader, &response_buf.writer);
    try std.testing.expect(!stop);

    var response_reader: std.Io.Reader = .fixed(response_buf.written());
    const parsed = try protocol.decode(protocol.Response, gpa, &response_reader);
    defer parsed.deinit();

    try std.testing.expectEqual(protocol.Status.ok, parsed.value.status);
    const report = parsed.value.report.?;
    try std.testing.expectEqualStrings("ts", report.language);
    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqualStrings("as any is not allowed", report.diagnostics[0].message);
}

test "daemon: processConnection stops on a shutdown request" {
    const frame = @import("../tests/server/connection.zig").frame;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const request_bytes = try frame(gpa, protocol.Request{
        .shutdown = true,
    });
    defer gpa.free(request_bytes);

    var reader: std.Io.Reader = .fixed(request_bytes);
    var response_buf: std.Io.Writer.Allocating = .init(gpa);
    defer response_buf.deinit();

    const stop = processConnection(gpa, fixtures.context(fixture), &reader, &response_buf.writer);
    try std.testing.expect(stop);

    var response_reader: std.Io.Reader = .fixed(response_buf.written());
    const parsed = try protocol.decode(protocol.Response, gpa, &response_reader);
    defer parsed.deinit();

    try std.testing.expectEqual(protocol.Status.ok, parsed.value.status);
    try std.testing.expect(parsed.value.report == null);
    try std.testing.expectEqualStrings("shutting down", parsed.value.message.?);
}

test "daemon: processConnection replies fail on a malformed frame" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var reader: std.Io.Reader = .fixed("Content-Length: 9\r\n\r\n{not json");
    var response_buf: std.Io.Writer.Allocating = .init(gpa);
    defer response_buf.deinit();

    const stop = processConnection(gpa, fixtures.context(fixture), &reader, &response_buf.writer);
    try std.testing.expect(!stop);

    var response_reader: std.Io.Reader = .fixed(response_buf.written());
    const parsed = try protocol.decode(protocol.Response, gpa, &response_reader);
    defer parsed.deinit();

    try std.testing.expectEqual(protocol.Status.fail, parsed.value.status);
    try std.testing.expectEqualStrings("malformed request", parsed.value.message.?);
}

test "daemon: indexing keeps source paths and skips ignored files and rule fixtures" {
    const test_fixture = @import("../test_fixture.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();
    const dir = project.tmp.dir;

    try dir.createDirPath(io, ".git");
    try dir.createDirPath(io, "rules/ts/tests");
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "generated.ts\n" });
    try dir.writeFile(io, .{ .sub_path = "rules/ts/example.kata", .data = test_fixture.kata_ident });
    for ([_][]const u8{ "first.ts", "second.ts", "generated.ts", "rules/ts/tests/example.ts" }) |path| {
        try dir.writeFile(io, .{ .sub_path = path, .data = "export const x = 1;" });
    }

    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();
    var index = try fixtures.repositoryProject(gpa, &fixture.engine);
    defer index.deinit();
    try buildIndex(io, gpa, project.root, &index);

    try std.testing.expectEqual(true, index.remove(try project.path("first.ts")));
    try std.testing.expectEqual(true, index.remove(try project.path("second.ts")));
    try std.testing.expectEqual(false, index.remove(try project.path("generated.ts")));
    try std.testing.expectEqual(false, index.remove(try project.path("rules/ts/tests/example.ts")));
}

test "daemon: language is inferred from the filename" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const resp = handle(fixtures.context(fixture), arena.allocator(), .{
        .filename = "/tmp/component.tsx",
        .source = "const C = () => <div>{(props as any).label}</div>;",
    });

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    try std.testing.expectEqualStrings("tsx", resp.report.?.language);
    try std.testing.expectEqual(@as(usize, 1), resp.report.?.diagnostics.len);
}

test "daemon: sweep unlinks dead kata sockets and spares everything else" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.writeFile(io, .{ .sub_path = "kata-0.0.1-1.sock", .data = "" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "kata.sock", .data = "" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "kata-current.sock", .data = "" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "other.sock", .data = "" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "kata-notes.txt", .data = "" });

    const socket_path = try project.path("kata-current.sock");

    sweepStaleSockets(io, gpa, socket_path);

    try std.testing.expectError(error.FileNotFound, project.tmp.dir.statFile(io, "kata-0.0.1-1.sock", .{}));
    try std.testing.expectError(error.FileNotFound, project.tmp.dir.statFile(io, "kata.sock", .{}));
    _ = try project.tmp.dir.statFile(io, "kata-current.sock", .{});
    _ = try project.tmp.dir.statFile(io, "other.sock", .{});
    _ = try project.tmp.dir.statFile(io, "kata-notes.txt", .{});
}
