const std = @import("std");

const lint = @import("engine");
const summary = @import("summary.zig");

const Counts = summary.Counts;
const RuleOverflow = summary.RuleOverflow;

pub const Report = struct {
    // File entries stream into one open document. finish also closes clean runs
    // where no file call started the object.
    stringify: std.json.Stringify,
    started: bool = false,

    pub fn init(writer: *std.Io.Writer) Report {
        return .{ .stringify = .{ .writer = writer } };
    }

    pub fn file(
        self: *Report,
        path: []const u8,
        source: []const u8,
        diagnostics: []const lint.diagnostic.Diagnostic,
    ) std.Io.Writer.Error!void {
        _ = source;

        if (diagnostics.len == 0) return;

        try self.entry(path, diagnostics);
    }

    pub fn project(self: *Report, violations: []const lint.project_rule.Violation) std.Io.Writer.Error!void {
        for (violations) |violation| try self.entry(violation.path, &.{violation.diagnostic});
    }

    pub fn finish(
        self: *Report,
        counts: Counts,
        overflow: []const RuleOverflow,
    ) std.Io.Writer.Error!void {
        try self.begin();
        try self.stringify.endArray();
        try self.stringify.objectField("summary");
        try self.stringify.write(.{
            .files = counts.files,
            .violations = counts.violations,
            .warnings = counts.warnings,
            .capped_rules = overflow,
        });
        try self.stringify.endObject();
        try self.stringify.writer.writeByte('\n');
        try self.stringify.writer.flush();
    }

    fn begin(self: *Report) std.Io.Writer.Error!void {
        if (self.started) return;

        self.started = true;

        try self.stringify.beginObject();
        try self.stringify.objectField("files");
        try self.stringify.beginArray();
    }

    fn entry(self: *Report, path: []const u8, diagnostics: []const lint.diagnostic.Diagnostic) std.Io.Writer.Error!void {
        try self.begin();
        try self.stringify.write(.{
            .path = path,
            .diagnostics = diagnostics,
        });
    }
};

test "json: clean run renders empty files and the summary" {
    const Reporter = @import("dispatch.zig").Reporter;

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.file("src/app.ts", "const x = 1;\n", &.{});
    try reporter.finish(.{ .files = 1, .violations = 0, .warnings = 0 }, &.{});

    try std.testing.expectEqualStrings(
        "{\"files\":[],\"summary\":{\"files\":1,\"violations\":0,\"warnings\":0,\"capped_rules\":[]}}\n",
        out.written(),
    );
}

test "json: files with diagnostics render as entries" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.file("src/clean.ts", "const x = 1;\n", &.{});
    try reporter.file("src/app.ts", "console.log(1);\n", &.{fixtures.noConsole(.@"error", "")});
    try reporter.file("src/other.ts", "console.log(2);\n", &.{fixtures.noConsole(.@"error", "")});
    try reporter.finish(.{ .files = 3, .violations = 2, .warnings = 0 }, &.{});

    const diagnostic_json =
        "{\"rule_id\":\"no-console\",\"language\":\"ts\",\"message\":\"console is not allowed\"," ++
        "\"range\":{\"start\":{\"line\":4,\"column\":2},\"end\":{\"line\":4,\"column\":9}}," ++
        "\"severity\":\"error\",\"demoted\":false,\"fingerprint\":\"\",\"context\":[]," ++
        "\"fix\":null,\"suggestions\":[],\"capped\":false}";

    try std.testing.expectEqualStrings(
        "{\"files\":[" ++
            "{\"path\":\"src/app.ts\",\"diagnostics\":[" ++ diagnostic_json ++ "]}," ++
            "{\"path\":\"src/other.ts\",\"diagnostics\":[" ++ diagnostic_json ++ "]}" ++
            "],\"summary\":{\"files\":3,\"violations\":2,\"warnings\":0,\"capped_rules\":[]}}\n",
        out.written(),
    );
}

test "json: project violations render as entries" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.project(&.{.{ .path = "src/service.ts", .diagnostic = fixtures.noConsole(.@"error", "") }});
    try reporter.finish(.{ .files = 1, .violations = 1, .warnings = 0 }, &.{});

    const diagnostic_json =
        "{\"rule_id\":\"no-console\",\"language\":\"ts\",\"message\":\"console is not allowed\"," ++
        "\"range\":{\"start\":{\"line\":4,\"column\":2},\"end\":{\"line\":4,\"column\":9}}," ++
        "\"severity\":\"error\",\"demoted\":false,\"fingerprint\":\"\",\"context\":[]," ++
        "\"fix\":null,\"suggestions\":[],\"capped\":false}";

    try std.testing.expectEqualStrings(
        "{\"files\":[" ++
            "{\"path\":\"src/service.ts\",\"diagnostics\":[" ++ diagnostic_json ++ "]}" ++
            "],\"summary\":{\"files\":1,\"violations\":1,\"warnings\":0,\"capped_rules\":[]}}\n",
        out.written(),
    );
}

test "json: populated context renders its complete shape" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var d = fixtures.noConsole(.@"error", "");
    d.context = &.{.{
        .kind = .method,
        .name = "render",
        .range = .{ .start = .{ .line = 1, .column = 2 }, .end = .{ .line = 3, .column = 3 } },
    }};

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.file("src/app.ts", "", &.{d});
    try reporter.finish(.{ .files = 1, .violations = 1, .warnings = 0 }, &.{});

    try std.testing.expectEqualStrings(
        "{\"files\":[{\"path\":\"src/app.ts\",\"diagnostics\":[" ++
            "{\"rule_id\":\"no-console\",\"language\":\"ts\",\"message\":\"console is not allowed\"," ++
            "\"range\":{\"start\":{\"line\":4,\"column\":2},\"end\":{\"line\":4,\"column\":9}}," ++
            "\"severity\":\"error\",\"demoted\":false,\"fingerprint\":\"\",\"context\":[" ++
            "{\"kind\":\"method\",\"name\":\"render\",\"range\":{\"start\":{\"line\":1,\"column\":2}," ++
            "\"end\":{\"line\":3,\"column\":3}}}],\"fix\":null,\"suggestions\":[]," ++
            "\"capped\":false}]}]," ++
            "\"summary\":{\"files\":1,\"violations\":1,\"warnings\":0,\"capped_rules\":[]}}\n",
        out.written(),
    );
}

test "json: warn severity serializes as warn" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.file("src/app.ts", "console.log(1);\n", &.{fixtures.noConsole(.warn, "")});
    try reporter.finish(.{ .files = 1, .violations = 0, .warnings = 1 }, &.{});

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"severity\":\"warn\"") != null);
}

test "json: output remains valid when values need escaping" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var d = fixtures.noConsole(.@"error", "");
    d.rule_id = "quotes-\"-and-newline-\n";
    d.message = "message with \"quotes\" and\na newline";

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.file("src/quoted-\"path.ts", "", &.{d});
    try reporter.finish(.{ .files = 1, .violations = 1, .warnings = 0 }, &.{});

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
}

test "json: populated fix and suggestions render their complete shape" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var d = fixtures.noConsole(.@"error", "");
    d.fix = .{
        .range = .{ .start = .{ .line = 4, .column = 2 }, .end = .{ .line = 4, .column = 9 } },
        .replacement = "Number.parseInt",
        .safety = .safe,
    };
    d.suggestions = &.{.{
        .label = "use unknown",
        .range = .{ .start = .{ .line = 4, .column = 2 }, .end = .{ .line = 4, .column = 9 } },
        .replacement = "unknown",
    }};

    var reporter = Reporter.init(std.testing.allocator, .json, &out.writer, false);
    try reporter.file("src/app.ts", "", &.{d});
    try reporter.finish(.{ .files = 1, .violations = 1, .warnings = 0 }, &.{});

    try std.testing.expectEqualStrings(
        "{\"files\":[{\"path\":\"src/app.ts\",\"diagnostics\":[" ++
            "{\"rule_id\":\"no-console\",\"language\":\"ts\",\"message\":\"console is not allowed\"," ++
            "\"range\":{\"start\":{\"line\":4,\"column\":2},\"end\":{\"line\":4,\"column\":9}}," ++
            "\"severity\":\"error\",\"demoted\":false,\"fingerprint\":\"\",\"context\":[]," ++
            "\"fix\":{\"range\":{\"start\":{\"line\":4,\"column\":2},\"end\":{\"line\":4,\"column\":9}}," ++
            "\"replacement\":\"Number.parseInt\",\"safety\":\"safe\"}," ++
            "\"suggestions\":[{\"label\":\"use unknown\"," ++
            "\"range\":{\"start\":{\"line\":4,\"column\":2},\"end\":{\"line\":4,\"column\":9}}," ++
            "\"replacement\":\"unknown\"}],\"capped\":false}]}]," ++
            "\"summary\":{\"files\":1,\"violations\":1,\"warnings\":0,\"capped_rules\":[]}}\n",
        out.written(),
    );
}
