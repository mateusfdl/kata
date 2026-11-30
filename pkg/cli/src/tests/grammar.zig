const std = @import("std");

const args = @import("../args.zig");

const Format = enum { pretty, json, text };

const Options = struct {
    text: []const u8,
    target: []const u8 = ".",
    lang: ?[]const u8 = null,
    format: Format = .pretty,
};

const grammar = args.grammar(Options, .{
    .flags = .{
        .{ .name = "lang", .field = .lang },
        .{ .name = "json", .field = .format, .value = .json },
        .{ .name = "text", .field = .format, .value = .text },
    },
    .positionals = .{ .{ .field = .text }, .{ .field = .target } },
});

pub fn expectParse(expected: grammar.Result, argv: []const [:0]const u8) !void {
    try std.testing.expectEqualDeep(expected, grammar.parse(argv));
}
