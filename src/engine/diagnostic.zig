const std = @import("std");

const source_location = @import("source_location.zig");

pub const Position = source_location.Position;
pub const Range = source_location.Range;

pub const Severity = enum {
    @"error",
    warn,
};

pub const Safety = enum {
    safe,
    unsafe,
};

pub const ContextKind = enum {
    function,
    method,
    class,
    namespace,
};

pub const Context = struct {
    kind: ContextKind,
    name: []const u8,
    range: Range,
};

pub const Fix = struct {
    range: Range,
    replacement: []const u8,
    safety: Safety,
};

pub const Suggestion = struct {
    label: []const u8,
    range: Range,
    replacement: []const u8,
};

pub const RuleScope = enum {
    language,
    project,
};

pub const Diagnostic = struct {
    rule_id: []const u8,
    language: []const u8,
    message: []const u8,
    range: Range,
    severity: Severity = .@"error",
    demoted: bool = false,
    fingerprint: []const u8 = "",
    context: []const Context = &.{},
    fix: ?Fix = null,
    suggestions: []const Suggestion = &.{},
    capped: bool = false,
    rule_scope: RuleScope = .language,

    pub fn jsonStringify(self: Diagnostic, stringify: anytype) !void {
        // rule_scope is internal cap metadata and is not part of the wire format.
        try stringify.write(.{
            .rule_id = self.rule_id,
            .language = self.language,
            .message = self.message,
            .range = self.range,
            .severity = self.severity,
            .demoted = self.demoted,
            .fingerprint = self.fingerprint,
            .context = self.context,
            .fix = self.fix,
            .suggestions = self.suggestions,
            .capped = self.capped,
        });
    }
};

pub const Report = struct {
    language: []const u8,
    diagnostics: []const Diagnostic,
    clean: bool,
};

pub fn hasErrors(diagnostics: []const Diagnostic) bool {
    for (diagnostics) |d| {
        if (d.severity == .@"error") return true;
    }

    return false;
}

pub fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
    if (a.range.start.line != b.range.start.line) {
        return a.range.start.line < b.range.start.line;
    }

    if (a.range.start.column != b.range.start.column) {
        return a.range.start.column < b.range.start.column;
    }

    if (a.range.end.line != b.range.end.line) {
        return a.range.end.line > b.range.end.line;
    }

    if (a.range.end.column != b.range.end.column) {
        return a.range.end.column > b.range.end.column;
    }

    switch (std.mem.order(u8, a.rule_id, b.rule_id)) {
        .lt => return true,
        .gt => return false,
        .eq => return std.mem.order(u8, a.message, b.message) == .lt,
    }
}

test "Diagnostic JSON field names compliance" {
    const gpa = std.testing.allocator;

    const d: Diagnostic = .{
        .rule_id = "no-as-any",
        .language = "ts",
        .message = "as any is not allowed",
        .range = .{
            .start = .{ .line = 0, .column = 11 },
            .end = .{ .line = 0, .column = 24 },
        },
    };

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(d, .{}, &out.writer);

    const s = out.written();
    try std.testing.expect(std.mem.indexOf(u8, s, "\"rule_id\":\"no-as-any\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"language\":\"ts\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"message\":\"as any is not allowed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"range\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"start\":{\"line\":0,\"column\":11}") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"end\":{\"line\":0,\"column\":24}") != null);
}
