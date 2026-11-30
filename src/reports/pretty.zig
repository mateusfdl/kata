const std = @import("std");

const lint = @import("engine");
const summary = @import("summary.zig");
const text = @import("text.zig");

const Counts = summary.Counts;
const RuleOverflow = summary.RuleOverflow;

const context_lines = 2;
const tab_width = 4;
const dim = "\x1b[2m";
const gutter_separator = " | ";
const reset = "\x1b[0m";

pub const Report = struct {
    writer: *std.Io.Writer,
    color: bool = false,

    pub fn file(
        self: *Report,
        path: []const u8,
        source: []const u8,
        diagnostics: []const lint.diagnostic.Diagnostic,
    ) std.Io.Writer.Error!void {
        for (diagnostics) |d| try self.frame(path, source, d);

        // A pretty file report is complete on its own. Flush it so long checks
        // show findings while later files are still running.
        if (diagnostics.len > 0) try self.writer.flush();
    }

    pub fn project(self: *Report, violations: []const lint.project_rule.Violation) std.Io.Writer.Error!void {
        var fallback = text.Report{ .writer = self.writer };

        try fallback.project(violations);
    }

    pub fn finish(
        self: *Report,
        counts: Counts,
        overflow: []const RuleOverflow,
    ) std.Io.Writer.Error!void {
        var fallback = text.Report{ .writer = self.writer };

        try fallback.finish(counts, overflow);
    }

    fn frame(self: *Report, path: []const u8, source: []const u8, d: lint.diagnostic.Diagnostic) std.Io.Writer.Error!void {
        try self.writer.print("{s}:{d}:{d} [{s}]", .{
            path,
            d.range.start.line + 1,
            d.range.start.column + 1,
            d.rule_id,
        });
        try self.enclosingContext(d.context);
        try self.writer.writeAll("\n\n");

        const marker: u8 = switch (d.severity) {
            .@"error" => 'x',
            .warn => '!',
        };

        try self.writer.writeAll("  ");
        try self.paint(d.severity);
        try self.writer.print("{c} {s}", .{ marker, d.message });
        try self.resetColor();
        try self.writer.writeAll("\n");
        try self.fixLines(d);
        try self.writer.writeAll("\n");

        const target: usize = d.range.start.line;
        const first = target -| context_lines;
        var window: [2 * context_lines + 1][]const u8 = undefined;
        var count: usize = 0;
        var idx: usize = 0;
        var iter = std.mem.splitScalar(u8, trimTrailingNewline(source), '\n');
        while (iter.next()) |line| : (idx += 1) {
            if (idx > target + context_lines) break;
            if (idx < first) continue;

            window[count] = line;
            count += 1;
        }

        if (count == 0) return;

        const width = digits(first + count);
        for (window[0..count], 0..) |line, i| {
            const line_idx = first + i;

            if (line_idx == target) {
                try self.paint(d.severity);
                try self.writer.writeAll(">");
                try self.resetColor();
                try self.writer.writeAll(" ");
                try self.gutterNum(line_idx + 1, width);
                try self.writer.writeAll(gutter_separator);
                try self.sourceLine(line);
                try self.writer.writeAll("\n");
                try self.caretLine(line, d, width);
            } else {
                try self.writer.writeAll("  ");
                try self.gutterNum(line_idx + 1, width);
                try self.writer.writeAll(gutter_separator);
                try self.sourceLine(line);
                try self.writer.writeAll("\n");
            }
        }

        try self.writer.writeAll("\n");
    }

    fn fixLines(self: *Report, d: lint.diagnostic.Diagnostic) std.Io.Writer.Error!void {
        if (d.fix) |fix| {
            try self.dimColor();
            try self.writer.print("  fix: {s}", .{replacementText(fix.replacement)});
            if (fix.safety == .unsafe) try self.writer.writeAll(" (unsafe)");
            try self.resetColor();
            try self.writer.writeAll("\n");
        }

        for (d.suggestions) |suggestion| {
            try self.dimColor();
            try self.writer.print("  suggest {s}: {s}", .{ suggestion.label, replacementText(suggestion.replacement) });
            try self.resetColor();
            try self.writer.writeAll("\n");
        }
    }

    fn enclosingContext(self: *Report, context: []const lint.diagnostic.Context) std.Io.Writer.Error!void {
        if (context.len == 0) return;

        try self.dimColor();

        var index = context.len;
        const first = context.len -| 2;
        while (index > first) {
            index -= 1;

            const entry = context[index];

            if (index == context.len - 1) {
                try self.writer.print(" in {s} {s}", .{ @tagName(entry.kind), entry.name });
            } else {
                try self.writer.print(" of {s} {s}", .{ @tagName(entry.kind), entry.name });
            }
        }

        try self.resetColor();
    }

    fn caretLine(self: *Report, line: []const u8, d: lint.diagnostic.Diagnostic, width: usize) std.Io.Writer.Error!void {
        const start_byte = @min(d.range.start.column, line.len);
        const end_byte = if (d.range.end.line == d.range.start.line) @min(d.range.end.column, line.len) else line.len;
        const start = renderedWidth(line[0..start_byte]);
        const span_end = renderedWidth(line[0..end_byte]);
        const carets = @max(span_end -| start, 1);

        try self.repeat(' ', width + 2);
        try self.writer.writeAll(gutter_separator);
        try self.repeat(' ', start);
        try self.paint(d.severity);
        try self.repeat('^', carets);
        try self.resetColor();
        try self.writer.writeAll("\n");
    }

    fn sourceLine(self: *Report, line: []const u8) std.Io.Writer.Error!void {
        var col: usize = 0;
        for (line) |c| {
            if (c == '\t') {
                const pad = tab_width - (col % tab_width);
                try self.repeat(' ', pad);

                col += pad;
            } else {
                try self.writer.writeByte(c);

                col += 1;
            }
        }
    }

    fn gutterNum(self: *Report, display: usize, width: usize) std.Io.Writer.Error!void {
        var buf: [20]u8 = undefined;
        const rendered = std.fmt.bufPrint(&buf, "{d}", .{display}) catch unreachable;

        try self.repeat(' ', width - rendered.len);
        try self.writer.writeAll(rendered);
    }

    fn paint(self: *Report, severity: lint.diagnostic.Severity) std.Io.Writer.Error!void {
        if (!self.color) return;

        try self.writer.writeAll(switch (severity) {
            .@"error" => "\x1b[31m",
            .warn => "\x1b[33m",
        });
    }

    fn dimColor(self: *Report) std.Io.Writer.Error!void {
        if (!self.color) return;

        try self.writer.writeAll(dim);
    }

    fn resetColor(self: *Report) std.Io.Writer.Error!void {
        if (!self.color) return;

        try self.writer.writeAll(reset);
    }

    fn repeat(self: *Report, byte: u8, n: usize) std.Io.Writer.Error!void {
        var i: usize = 0;

        while (i < n) : (i += 1) try self.writer.writeByte(byte);
    }
};

fn trimTrailingNewline(source: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, source, "\n")) source[0 .. source.len - 1] else source;
}

fn digits(value: usize) usize {
    var count: usize = 1;
    var remaining = value;

    while (remaining >= 10) : (remaining /= 10) count += 1;

    return count;
}

fn replacementText(replacement: []const u8) []const u8 {
    return if (replacement.len == 0) "remove" else replacement;
}

fn renderedWidth(prefix: []const u8) usize {
    var col: usize = 0;

    for (prefix) |c| {
        col += if (c == '\t') tab_width - (col % tab_width) else 1;
    }

    return col;
}

test "pretty: frames a violation with two context lines each side" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "one\ntwo\nthree\nfour\n  console.log(1);\nsix\nseven\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 4, .column = 2 },
        .end = .{ .line = 4, .column = 13 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:5:3 [no-console]\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "  3 | three\n" ++
            "  4 | four\n" ++
            "> 5 |   console.log(1);\n" ++
            "    |   ^^^^^^^^^^^\n" ++
            "  6 | six\n" ++
            "  7 | seven\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: violation on the first line has no leading context" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "console.log(1);\nafter1\nafter2\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console]\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "> 1 | console.log(1);\n" ++
            "    | ^^^^^^^^^^^^^^^\n" ++
            "  2 | after1\n" ++
            "  3 | after2\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: violation on the last line has no trailing context" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "a\nb\nconsole.log(1);\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 2, .column = 0 },
        .end = .{ .line = 2, .column = 15 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:3:1 [no-console]\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "  1 | a\n" ++
            "  2 | b\n" ++
            "> 3 | console.log(1);\n" ++
            "    | ^^^^^^^^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: tabs before a violation align the underline with the rendered source" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "func main() {\n\t\t_, err := send()\n}\n";
    const d = fixtures.diagnostic("no-swallowed-errors", "blank identifier discarding function return", .{
        .start = .{ .line = 1, .column = 2 },
        .end = .{ .line = 1, .column = 8 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:2:3 [no-swallowed-errors]\n" ++
            "\n" ++
            "  x blank identifier discarding function return\n" ++
            "\n" ++
            "  1 | func main() {\n" ++
            "> 2 |         _, err := send()\n" ++
            "    |         ^^^^^^\n" ++
            "  3 | }\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: tabs inside a violation keep caret width aligned" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "value\t:= call()\n";
    const d = fixtures.diagnostic("assignment", "assignment is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 8 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [assignment]\n" ++
            "\n" ++
            "  x assignment is not allowed\n" ++
            "\n" ++
            "> 1 | value   := call()\n" ++
            "    | ^^^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: multi-line node underlines to the end of the first line" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "foo(\n  bar,\n);\n";
    const d = fixtures.diagnostic("no-foo", "foo is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 2, .column = 2 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-foo]\n" ++
            "\n" ++
            "  x foo is not allowed\n" ++
            "\n" ++
            "> 1 | foo(\n" ++
            "    | ^^^^\n" ++
            "  2 |   bar,\n" ++
            "  3 | );\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: warn severity uses the bang marker" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "console.log(1);\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .warn);
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console]\n" ++
            "\n" ++
            "  ! console is not allowed\n" ++
            "\n" ++
            "> 1 | console.log(1);\n" ++
            "    | ^^^^^^^^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: gutter aligns double-digit line numbers" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nconsole.log(1);\nl10\nl11\nl12\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 8, .column = 0 },
        .end = .{ .line = 8, .column = 15 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:9:1 [no-console]\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "   7 | l7\n" ++
            "   8 | l8\n" ++
            ">  9 | console.log(1);\n" ++
            "     | ^^^^^^^^^^^^^^^\n" ++
            "  10 | l10\n" ++
            "  11 | l11\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: location includes innermost enclosing contexts" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "console.log(1);\n";
    var d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .@"error");
    d.context = &.{
        .{
            .kind = .namespace,
            .name = "App",
            .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 5, .column = 1 } },
        },
        .{
            .kind = .class,
            .name = "Editor",
            .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 4, .column = 1 } },
        },
        .{
            .kind = .method,
            .name = "render",
            .range = .{ .start = .{ .line = 1, .column = 2 }, .end = .{ .line = 3, .column = 3 } },
        },
    };
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console] in method render of class Editor\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "> 1 | console.log(1);\n" ++
            "    | ^^^^^^^^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: location includes one enclosing context" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "console.log(1);\n";
    var d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .@"error");
    d.context = &.{.{
        .kind = .function,
        .name = "handler",
        .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 0, .column = 15 } },
    }};
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console] in function handler\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "> 1 | console.log(1);\n" ++
            "    | ^^^^^^^^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: project violations fall back to the plain line" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    const d = fixtures.diagnostic("domain-no-infra", "import denied", .{
        .start = .{ .line = 0, .column = 20 },
        .end = .{ .line = 0, .column = 33 },
    }, .@"error");
    try reporter.project(&.{.{ .path = "src/domain/user.ts", .diagnostic = d }});

    try std.testing.expectEqualStrings(
        "src/domain/user.ts:1:21 [domain-no-infra] import denied\n",
        out.written(),
    );
}

test "pretty: finish renders the summary" {
    const Reporter = @import("dispatch.zig").Reporter;

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.finish(.{ .files = 3, .violations = 2, .warnings = 1 }, &.{});

    try std.testing.expectEqualStrings("checked 3 files, 2 violations, 1 warnings\n", out.written());
}

test "pretty: file flushes a complete report" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");
    const FlushSink = @import("../tests/reports/flush_sink.zig").Sink;

    var sink: FlushSink = .{};
    sink.bind();

    const source = "console.log(1);\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &sink.interface, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console]\n" ++
            "\n" ++
            "  x console is not allowed\n" ++
            "\n" ++
            "> 1 | console.log(1);\n" ++
            "    | ^^^^^^^^^^^^^^^\n" ++
            "\n",
        sink.written(),
    );
}

test "pretty: color dims enclosing context" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "console.log(1);\n";
    var d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .@"error");
    d.context = &.{.{
        .kind = .function,
        .name = "handler",
        .range = .{ .start = .{ .line = 0, .column = 0 }, .end = .{ .line = 0, .column = 15 } },
    }};
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, true);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console]\x1b[2m in function handler\x1b[0m\n" ++
            "\n" ++
            "  \x1b[31mx console is not allowed\x1b[0m\n" ++
            "\n" ++
            "\x1b[31m>\x1b[0m 1 | console.log(1);\n" ++
            "    | \x1b[31m^^^^^^^^^^^^^^^\x1b[0m\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: color renders severity and carets in ansi codes" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "console.log(1);\n";
    const d = fixtures.diagnostic("no-console", "console is not allowed", .{
        .start = .{ .line = 0, .column = 0 },
        .end = .{ .line = 0, .column = 15 },
    }, .@"error");
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, true);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:1 [no-console]\n" ++
            "\n" ++
            "  \x1b[31mx console is not allowed\x1b[0m\n" ++
            "\n" ++
            "\x1b[31m>\x1b[0m 1 | console.log(1);\n" ++
            "    | \x1b[31m^^^^^^^^^^^^^^^\x1b[0m\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: renders the fix line under the message" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "const n = parseInt(x);\n";
    var d = fixtures.diagnostic("prefer-number-parseint", "Prefer Number.parseInt", .{
        .start = .{ .line = 0, .column = 10 },
        .end = .{ .line = 0, .column = 18 },
    }, .@"error");
    d.fix = .{
        .range = .{ .start = .{ .line = 0, .column = 10 }, .end = .{ .line = 0, .column = 18 } },
        .replacement = "Number.parseInt",
        .safety = .safe,
    };
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:11 [prefer-number-parseint]\n" ++
            "\n" ++
            "  x Prefer Number.parseInt\n" ++
            "  fix: Number.parseInt\n" ++
            "\n" ++
            "> 1 | const n = parseInt(x);\n" ++
            "    |           ^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: marks unsafe fixes and renders deletions as remove" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "const n = parseInt(x);\n";
    var d = fixtures.diagnostic("no-parseint", "no parseInt", .{
        .start = .{ .line = 0, .column = 10 },
        .end = .{ .line = 0, .column = 18 },
    }, .@"error");
    d.fix = .{
        .range = .{ .start = .{ .line = 0, .column = 10 }, .end = .{ .line = 0, .column = 22 } },
        .replacement = "",
        .safety = .unsafe,
    };
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:11 [no-parseint]\n" ++
            "\n" ++
            "  x no parseInt\n" ++
            "  fix: remove (unsafe)\n" ++
            "\n" ++
            "> 1 | const n = parseInt(x);\n" ++
            "    |           ^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}

test "pretty: renders suggestion lines with labels" {
    const Reporter = @import("dispatch.zig").Reporter;
    const fixtures = @import("../tests/reports/utils.zig");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const source = "const y = v as any;\n";
    var d = fixtures.diagnostic("no-as-any", "as any is not allowed", .{
        .start = .{ .line = 0, .column = 10 },
        .end = .{ .line = 0, .column = 18 },
    }, .@"error");
    d.suggestions = &.{
        .{
            .label = "use unknown",
            .range = .{ .start = .{ .line = 0, .column = 15 }, .end = .{ .line = 0, .column = 18 } },
            .replacement = "unknown",
        },
        .{
            .label = "drop the cast",
            .range = .{ .start = .{ .line = 0, .column = 11 }, .end = .{ .line = 0, .column = 18 } },
            .replacement = "",
        },
    };
    var reporter = Reporter.init(std.testing.allocator, .pretty, &out.writer, false);
    try reporter.file("src/app.ts", source, &.{d});

    try std.testing.expectEqualStrings(
        "src/app.ts:1:11 [no-as-any]\n" ++
            "\n" ++
            "  x as any is not allowed\n" ++
            "  suggest use unknown: unknown\n" ++
            "  suggest drop the cast: remove\n" ++
            "\n" ++
            "> 1 | const y = v as any;\n" ++
            "    |           ^^^^^^^^\n" ++
            "\n",
        out.written(),
    );
}
