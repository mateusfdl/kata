const std = @import("std");

const cli = @import("../root.zig");

const Format = enum { pretty, json, text };

const Build = struct {
    target: []const u8 = ".",
    format: Format = .pretty,
};

const Fetch = struct {
    url: []const u8,
    token: []const u8,
};

const Stdin = struct { lang: ?[]const u8 = null };

const Ran = union(enum) {
    help,
    version,
    build: Build,
    fetch: Fetch,
    stdin: Stdin,
};

fn runBuild(_: void, options: Build) !Ran {
    return .{ .build = options };
}

fn runFetch(_: void, options: Fetch) !Ran {
    return .{ .fetch = options };
}

fn runStdin(_: void, options: Stdin) !Ran {
    return .{ .stdin = options };
}

fn runVersion(_: void) !Ran {
    return .version;
}

const build = cli.command(Build, .{
    .name = "build",
    .positionals = .{.{ .field = .target, .label = "path" }},
    .flags = .{
        .{ .name = "json", .field = .format, .value = .json },
        .{ .name = "text", .field = .format, .value = .text },
    },
    .run = runBuild,
});

const fetch = cli.command(Fetch, .{
    .name = "fetch",
    .positionals = .{.{ .field = .url, .label = "<url>" }},
    .flags = .{.{ .name = "token", .field = .token, .label = "<secret>", .hint = " (see TOOL_TOKEN)" }},
    .run = runFetch,
});

const lang_flag = .{ .name = "lang", .field = .lang, .label = "<name>" };

const stdin = cli.command(Stdin, .{
    .name = "",
    .flags = .{lang_flag},
    .usage_forms = .{
        "[" ++ cli.flagLabel(lang_flag) ++ "] < source",
        "< source  (guess the language)",
    },
    .run = runStdin,
});

const tool = cli.app(Ran, .{
    .name = "tool",
    .help_result = Ran.help,
    .commands = .{ build, fetch },
    .default = build,
    .root = stdin,
    .leading_flags = .{.{ .name = "version", .run = runVersion }},
});

const Expected = struct {
    result: anyerror!Ran,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

pub fn expectDispatch(expected: Expected, argv: []const [:0]const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();

    try std.testing.expectEqualDeep(expected.result, tool.dispatch({}, &out.writer, &err.writer, argv));
    try std.testing.expectEqualStrings(expected.stdout, out.written());
    try std.testing.expectEqualStrings(expected.stderr, err.written());
}

pub fn expectUsageError(stderr: []const u8, argv: []const [:0]const u8) !void {
    try expectDispatch(.{ .result = error.UsageReported, .stderr = stderr }, argv);
}
