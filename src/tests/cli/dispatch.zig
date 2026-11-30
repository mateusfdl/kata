const std = @import("std");

const dispatch = @import("../../cli/app.zig").dispatch;
const TestEnv = @import("env.zig").TestEnv;

pub fn expectUsageError(expected_stderr: []const u8, argv: []const [:0]const u8) !void {
    var terminal: TestEnv = .init("");
    defer terminal.deinit();

    try std.testing.expectError(error.UsageReported, dispatch(terminal.env(), argv));
    try std.testing.expectEqualStrings(expected_stderr, terminal.err.written());
    try std.testing.expectEqualStrings("", terminal.out.written());
}
