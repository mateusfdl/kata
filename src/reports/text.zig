const std = @import("std");

const lint = @import("engine");
const summary = @import("summary.zig");

const Counts = summary.Counts;
const RuleOverflow = summary.RuleOverflow;

pub const Report = struct {
    writer: *std.Io.Writer,

    pub fn file(
        self: *Report,
        path: []const u8,
        source: []const u8,
        diagnostics: []const lint.diagnostic.Diagnostic,
    ) std.Io.Writer.Error!void {
        _ = source;

        for (diagnostics) |d| try self.printDiagnostic(path, d);
    }

    pub fn project(self: *Report, violations: []const lint.project_rule.Violation) std.Io.Writer.Error!void {
        for (violations) |v| try self.printDiagnostic(v.path, v.diagnostic);
    }

    pub fn finish(
        self: *Report,
        counts: Counts,
        overflow: []const RuleOverflow,
    ) std.Io.Writer.Error!void {
        for (overflow) |o| {
            try self.writer.print("rule {s}: and {d} more in {d} files\n", .{
                o.rule_id,
                o.suppressed,
                o.files,
            });
        }

        try self.writer.print("checked {d} files, {d} violations, {d} warnings\n", .{
            counts.files,
            counts.violations,
            counts.warnings,
        });

        try self.writer.flush();
    }

    fn printDiagnostic(self: *Report, path: []const u8, d: lint.diagnostic.Diagnostic) std.Io.Writer.Error!void {
        const marker: []const u8 = switch (d.severity) {
            .@"error" => "",
            .warn => "warn ",
        };

        try self.writer.print("{s}:{d}:{d} {s}[{s}] {s}\n", .{
            path,
            d.range.start.line + 1,
            d.range.start.column + 1,
            marker,
            d.rule_id,
            d.message,
        });
    }
};

test "text: file renders one line per diagnostic" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .text, &out.writer, false);
    try reporter.file("src/app.ts", "const x = 1;\n", &.{
        fixtures.noConsole(.@"error", ""),
        fixtures.noConsole(.warn, ""),
    });

    try std.testing.expectEqualStrings(
        "src/app.ts:5:3 [no-console] console is not allowed\n" ++
            "src/app.ts:5:3 warn [no-console] console is not allowed\n",
        out.written(),
    );
}

test "text: project renders the violation path" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .text, &out.writer, false);
    try reporter.project(&.{.{ .path = "src/service.ts", .diagnostic = fixtures.noConsole(.@"error", "") }});

    try std.testing.expectEqualStrings(
        "src/service.ts:5:3 [no-console] console is not allowed\n",
        out.written(),
    );
}

test "text: finish renders the summary" {
    const Reporter = @import("dispatch.zig").Reporter;

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .text, &out.writer, false);
    try reporter.finish(.{ .files = 3, .violations = 2, .warnings = 1 }, &.{});

    try std.testing.expectEqualStrings("checked 3 files, 2 violations, 1 warnings\n", out.written());
}
