const diagnostic = @import("../../engine/diagnostic.zig");

pub fn finding(
    rule_id: []const u8,
    severity: diagnostic.Severity,
    fp: []const u8,
    start_line: u32,
    start_column: u32,
    end_line: u32,
    end_column: u32,
) diagnostic.Diagnostic {
    return .{
        .rule_id = rule_id,
        .language = "ts",
        .message = "message",
        .range = .{
            .start = .{ .line = start_line, .column = start_column },
            .end = .{ .line = end_line, .column = end_column },
        },
        .severity = severity,
        .fingerprint = fp,
    };
}
