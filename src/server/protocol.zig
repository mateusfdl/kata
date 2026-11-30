const std = @import("std");

const diagnostic = @import("engine").diagnostic;
const language = @import("engine").language;
const linting = @import("linting.zig");

pub const max_frame_bytes: usize = 16 * 1024 * 1024;

const content_length_prefix = "Content-Length:";

pub const Status = enum { ok, fail };

pub const Request = struct {
    shutdown: bool = false,
    language: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    source: ?[]const u8 = null,

    pub fn fromInput(input: linting.Input) Request {
        return .{ .language = input.language.toString(), .filename = input.filename, .source = input.source };
    }

    pub fn lintInput(self: Request) error{ UnexpectedShutdown, MissingLanguage, UnsupportedLanguage, MissingSource }!linting.Input {
        if (self.shutdown) return error.UnexpectedShutdown;
        const resolved = switch (language.resolve(self.language orelse "", self.filename orelse "")) {
            .ok => |name| name,
            .missing => return error.MissingLanguage,
            .unsupported_language, .unknown_extension => return error.UnsupportedLanguage,
        };
        return .{ .language = resolved, .source = self.source orelse return error.MissingSource, .filename = self.filename };
    }
};

pub const Response = struct {
    status: Status,
    report: ?diagnostic.Report = null,
    message: ?[]const u8 = null,

    pub fn lintReport(self: Response) error{ InvalidLintResponse, RemoteLintFailed }!diagnostic.Report {
        switch (self.status) {
            .ok => {
                if (self.message != null) return error.InvalidLintResponse;
                return self.report orelse error.InvalidLintResponse;
            },
            .fail => {
                if (self.report != null or self.message == null) return error.InvalidLintResponse;
                return error.RemoteLintFailed;
            },
        }
    }
};

pub const FrameError = error{
    MissingContentLength,
    InvalidContentLength,
    FrameTooLarge,
} || std.Io.Reader.DelimiterError || std.mem.Allocator.Error;

pub fn writeFrame(w: *std.Io.Writer, payload: []const u8) std.Io.Writer.Error!void {
    try w.print("Content-Length: {d}\r\n\r\n", .{payload.len});
    try w.writeAll(payload);
    try w.flush();
}

pub fn readFrame(r: *std.Io.Reader, gpa: std.mem.Allocator, max_bytes: usize) FrameError![]u8 {
    var content_length: ?usize = null;
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        const header = std.mem.trimEnd(u8, line, "\r\n");
        if (header.len == 0) break;
        if (!std.mem.startsWith(u8, header, content_length_prefix)) continue;

        const value = std.mem.trim(u8, header[content_length_prefix.len..], " ");

        content_length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidContentLength;
    }

    const len = content_length orelse return error.MissingContentLength;
    if (len > max_bytes) return error.FrameTooLarge;

    return r.readAlloc(gpa, len);
}

pub fn encode(gpa: std.mem.Allocator, w: *std.Io.Writer, value: anytype) !void {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();

    try std.json.Stringify.value(value, .{}, &buf.writer);
    try writeFrame(w, buf.written());
}

pub fn decode(comptime T: type, gpa: std.mem.Allocator, r: *std.Io.Reader) !std.json.Parsed(T) {
    const body = try readFrame(r, gpa, max_frame_bytes);
    defer gpa.free(body);

    return std.json.parseFromSlice(T, gpa, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

test "protocol: lint input preserves resolved language and required source" {
    const request: Request = .{ .filename = "a.ts", .source = "" };
    const input = try request.lintInput();
    try std.testing.expectEqual(language.Name.ts, input.language);
    try std.testing.expectEqualStrings("", input.source);
    try std.testing.expectEqualStrings("a.ts", input.filename.?);
    const absent: Request = .{ .language = "ts" };
    try std.testing.expectError(error.MissingSource, absent.lintInput());
    const shutdown: Request = .{ .shutdown = true, .language = "ts", .source = "" };
    try std.testing.expectError(error.UnexpectedShutdown, shutdown.lintInput());
}

test "protocol: a lint reply cannot mix success and failure fields" {
    const report: diagnostic.Report = .{ .language = "ts", .diagnostics = &.{}, .clean = true };
    const valid: Response = .{ .status = .ok, .report = report };
    try std.testing.expectEqualDeep(report, try valid.lintReport());
    const contradictory: Response = .{ .status = .fail, .report = report, .message = "failed" };
    try std.testing.expectError(error.InvalidLintResponse, contradictory.lintReport());
    const ambiguous: Response = .{ .status = .ok, .report = report, .message = "failed" };
    try std.testing.expectError(error.InvalidLintResponse, ambiguous.lintReport());
    const absent: Response = .{ .status = .ok };
    try std.testing.expectError(error.InvalidLintResponse, absent.lintReport());
    const failed: Response = .{ .status = .fail, .message = "lint failed" };
    try std.testing.expectError(error.RemoteLintFailed, failed.lintReport());
}

test "protocol: request round-trips with all fields" {
    const frame = @import("../tests/server/connection.zig").frame;

    const gpa = std.testing.allocator;

    const req: Request = .{
        .language = "ts",
        .filename = "/tmp/foo.ts",
        .source = "const x = 1;\nconst y = 2;\n",
    };

    const bytes = try frame(gpa, req);
    defer gpa.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try decode(Request, gpa, &reader);
    defer parsed.deinit();

    try std.testing.expectEqual(false, parsed.value.shutdown);
    try std.testing.expectEqualStrings("ts", parsed.value.language.?);
    try std.testing.expectEqualStrings("/tmp/foo.ts", parsed.value.filename.?);
    try std.testing.expectEqualStrings("const x = 1;\nconst y = 2;\n", parsed.value.source.?);
}

test "protocol: request round-trips with null optionals" {
    const frame = @import("../tests/server/connection.zig").frame;

    const gpa = std.testing.allocator;

    const req: Request = .{};

    const bytes = try frame(gpa, req);
    defer gpa.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try decode(Request, gpa, &reader);
    defer parsed.deinit();

    try std.testing.expectEqual(false, parsed.value.shutdown);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.language);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.filename);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.source);
}

test "protocol: response round-trips with a populated report" {
    const frame = @import("../tests/server/connection.zig").frame;

    const gpa = std.testing.allocator;

    const context = [_]diagnostic.Context{.{
        .kind = .method,
        .name = "render",
        .range = .{
            .start = .{ .line = 1, .column = 2 },
            .end = .{ .line = 3, .column = 3 },
        },
    }};
    const diagnostics = [_]diagnostic.Diagnostic{.{
        .rule_id = "no-as-any",
        .language = "ts",
        .message = "as any is not allowed",
        .range = .{
            .start = .{ .line = 0, .column = 11 },
            .end = .{ .line = 0, .column = 24 },
        },
        .severity = .warn,
        .demoted = true,
        .fingerprint = "abc123",
        .context = &context,
        .fix = .{
            .range = .{
                .start = .{ .line = 0, .column = 11 },
                .end = .{ .line = 0, .column = 24 },
            },
            .replacement = "unknown",
            .safety = .unsafe,
        },
        .suggestions = &.{.{
            .label = "use unknown",
            .range = .{
                .start = .{ .line = 0, .column = 11 },
                .end = .{ .line = 0, .column = 24 },
            },
            .replacement = "unknown",
        }},
    }};

    const resp: Response = .{
        .status = .ok,
        .report = .{
            .language = "ts",
            .diagnostics = &diagnostics,
            .clean = false,
        },
    };

    const bytes = try frame(gpa, resp);
    defer gpa.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try decode(Response, gpa, &reader);
    defer parsed.deinit();

    try std.testing.expectEqual(Status.ok, parsed.value.status);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.message);

    const report = parsed.value.report.?;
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
    try std.testing.expectEqual(diagnostic.Severity.warn, d.severity);
    try std.testing.expectEqual(true, d.demoted);
    try std.testing.expectEqualStrings("abc123", d.fingerprint);
    const fix = d.fix.?;
    try std.testing.expectEqualStrings("unknown", fix.replacement);
    try std.testing.expectEqual(diagnostic.Safety.unsafe, fix.safety);
    try std.testing.expectEqual(@as(u32, 11), fix.range.start.column);
    try std.testing.expectEqual(@as(u32, 24), fix.range.end.column);
    try std.testing.expectEqual(@as(usize, 1), d.suggestions.len);
    try std.testing.expectEqualStrings("use unknown", d.suggestions[0].label);
    try std.testing.expectEqualStrings("unknown", d.suggestions[0].replacement);
    try std.testing.expectEqual(@as(usize, 1), d.context.len);
    try std.testing.expectEqual(diagnostic.ContextKind.method, d.context[0].kind);
    try std.testing.expectEqualStrings("render", d.context[0].name);
    try std.testing.expectEqual(diagnostic.Range{
        .start = .{ .line = 1, .column = 2 },
        .end = .{ .line = 3, .column = 3 },
    }, d.context[0].range);
}

test "protocol: readFrame returns the exact body" {
    const gpa = std.testing.allocator;

    var reader: std.Io.Reader = .fixed("Content-Length: 5\r\n\r\nhello");
    const body = try readFrame(&reader, gpa, max_frame_bytes);
    defer gpa.free(body);

    try std.testing.expectEqualStrings("hello", body);
}

test "protocol: readFrame rejects a missing Content-Length" {
    const gpa = std.testing.allocator;

    var reader: std.Io.Reader = .fixed("\r\n\r\nhello");
    try std.testing.expectError(error.MissingContentLength, readFrame(&reader, gpa, max_frame_bytes));
}

test "protocol: readFrame rejects a non-numeric Content-Length" {
    const gpa = std.testing.allocator;

    var reader: std.Io.Reader = .fixed("Content-Length: abc\r\n\r\nhello");
    try std.testing.expectError(error.InvalidContentLength, readFrame(&reader, gpa, max_frame_bytes));
}

test "protocol: readFrame rejects a frame larger than the limit" {
    const gpa = std.testing.allocator;

    var reader: std.Io.Reader = .fixed("Content-Length: 1000\r\n\r\n");
    try std.testing.expectError(error.FrameTooLarge, readFrame(&reader, gpa, 16));
}

test "protocol: readFrame rejects a truncated body" {
    const gpa = std.testing.allocator;

    var reader: std.Io.Reader = .fixed("Content-Length: 100\r\n\r\nshort");
    try std.testing.expectError(error.EndOfStream, readFrame(&reader, gpa, max_frame_bytes));
}

test "protocol: decode rejects an invalid JSON body" {
    const gpa = std.testing.allocator;

    var reader: std.Io.Reader = .fixed("Content-Length: 9\r\n\r\n{not json");
    try std.testing.expectError(error.SyntaxError, decode(Request, gpa, &reader));
}
