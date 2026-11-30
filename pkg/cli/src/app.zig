const std = @import("std");

const args = @import("args.zig");
const flag_spec = @import("flag_spec.zig");
const names = @import("names.zig");
const usage_text = @import("usage.zig");

pub fn app(comptime Result: type, comptime spec: anytype) type {
    const leading_flags = if (@hasField(@TypeOf(spec), "leading_flags")) spec.leading_flags else .{};
    const leading_flag_names = flag_spec.texts(leading_flags);

    comptime {
        names.requireUnique("command", spec.name, &names.of(spec.commands));
        names.requireUnique("flag", spec.name, &(spec.root.flag_names ++ leading_flag_names ++ .{flag_spec.help}));
    }

    return struct {
        const usage = appUsage(spec, &leading_flag_names);

        pub fn dispatch(context: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer, argv: []const [:0]const u8) !Result {
            if (argv.len == 0) return invoke(spec.default, context, stdout, stderr, argv);

            const first = argv[0];
            if (isHelp(first)) return printHelp(stdout, usage);

            if (flag_spec.isFlag(first)) {
                inline for (leading_flags) |flag| {
                    if (std.mem.eql(u8, first, comptime flag_spec.text(flag))) return flag.run(context);
                }

                return invoke(spec.root, context, stdout, stderr, argv);
            }

            inline for (spec.commands) |cmd| {
                if (std.mem.eql(u8, first, cmd.name)) return invoke(cmd, context, stdout, stderr, argv[1..]);
            }

            return usageError(stderr, "unknown subcommand: \"{s}\"\n{s}", .{ first, usage });
        }

        fn invoke(comptime cmd: type, context: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer, argv: []const [:0]const u8) !Result {
            for (argv) |arg| {
                if (isHelp(arg)) return printHelp(stdout, cmd.usage(spec.name));
            }

            return switch (cmd.parse(argv)) {
                .ok => |options| cmd.run(context, options),
                .invalid => |invalid| reportInvalid(cmd, stderr, invalid),
            };
        }

        fn reportInvalid(comptime cmd: type, stderr: *std.Io.Writer, invalid: args.Invalid) !Result {
            const label = if (cmd.name.len == 0) spec.name else spec.name ++ " " ++ cmd.name;
            const cmd_usage = cmd.usage(spec.name);

            return switch (invalid) {
                .unexpected => |arg| usageError(stderr, "{s}: unexpected argument \"{s}\"\n{s}", .{ label, arg, cmd_usage }),
                .missing_value => |flag| usageError(stderr, "{s}: \"{s}\" requires a value\n{s}", .{ label, flag, cmd_usage }),
                .missing_flag => |message| usageError(stderr, "{s}: {s}\n", .{ label, message }),
                .missing_positional => usageError(stderr, "{s}", .{cmd_usage}),
            };
        }

        fn printHelp(stdout: *std.Io.Writer, text: []const u8) !Result {
            try stdout.writeAll(text);
            try stdout.flush();

            return spec.help_result;
        }
    };
}

pub fn usageError(stderr: *std.Io.Writer, comptime fmt: []const u8, values: anytype) (std.Io.Writer.Error || error{UsageReported}) {
    try stderr.print(fmt, values);
    try stderr.flush();

    return error.UsageReported;
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, flag_spec.help);
}

fn appUsage(comptime spec: anytype, comptime leading_flag_names: []const []const u8) []const u8 {
    const program = spec.name;

    var text: []const u8 = "";
    if (spec.default.name.len > 0) {
        text = text ++ usage_text.line(&.{program ++ "  (same as " ++ program ++ " " ++ spec.default.name ++ ")"});
    }

    for (spec.commands) |cmd| text = text ++ cmd.usage(program);
    text = text ++ spec.root.usage(program);
    for (leading_flag_names) |flag_name| text = text ++ usage_text.line(&.{ program, flag_name });

    return text ++ usage_text.line(&.{ program, flag_spec.help });
}

test "dispatch: no arguments run the default command" {
    const expectDispatch = @import("tests/dispatch.zig").expectDispatch;

    try expectDispatch(.{ .result = .{ .build = .{} } }, &.{});
}

test "dispatch: the first word selects a command that parses the other arguments" {
    const expectDispatch = @import("tests/dispatch.zig").expectDispatch;

    try expectDispatch(.{ .result = .{ .build = .{ .target = "src", .format = .json } } }, &.{ "build", "src", "--json" });
    try expectDispatch(
        .{ .result = .{ .fetch = .{ .url = "host", .token = "abc" } } },
        &.{ "fetch", "--token=abc", "host" },
    );
}

test "dispatch: a leading flag runs alone" {
    const expectDispatch = @import("tests/dispatch.zig").expectDispatch;

    try expectDispatch(.{ .result = .version }, &.{"--version"});
}

test "dispatch: other flags in the first position go to the root command" {
    const expectDispatch = @import("tests/dispatch.zig").expectDispatch;

    try expectDispatch(.{ .result = .{ .stdin = .{ .lang = "go" } } }, &.{ "--lang", "go" });
}

test "dispatch: '--help' in the first position prints the usage of all commands" {
    const expectDispatch = @import("tests/dispatch.zig").expectDispatch;

    const usage_all = @embedFile("tests/help.txt");

    try expectDispatch(.{ .result = .help, .stdout = usage_all }, &.{"--help"});
}

test "dispatch: '--help' after a command prints the usage of that command" {
    const expectDispatch = @import("tests/dispatch.zig").expectDispatch;

    const usage_build = "usage: tool build [path] [--json|--text]\n";
    const usage_fetch = "usage: tool fetch <url> --token <secret>\n";
    const usage_stdin = "usage: tool [--lang <name>] < source\nusage: tool < source  (guess the language)\n";

    try expectDispatch(.{ .result = .help, .stdout = usage_build }, &.{ "build", "src", "--help" });
    try expectDispatch(.{ .result = .help, .stdout = usage_fetch }, &.{ "fetch", "--help" });
    try expectDispatch(.{ .result = .help, .stdout = usage_stdin }, &.{ "--lang", "--help" });
}

test "dispatch: an unknown command reports the usage of all commands" {
    const expectUsageError = @import("tests/dispatch.zig").expectUsageError;

    const usage_all = @embedFile("tests/help.txt");

    try expectUsageError("unknown subcommand: \"deploy\"\n" ++ usage_all, &.{"deploy"});
}

test "dispatch: an unexpected argument reports the command usage" {
    const expectUsageError = @import("tests/dispatch.zig").expectUsageError;

    const usage_build = "usage: tool build [path] [--json|--text]\n";
    const usage_stdin = "usage: tool [--lang <name>] < source\nusage: tool < source  (guess the language)\n";

    try expectUsageError("tool build: unexpected argument \"extra\"\n" ++ usage_build, &.{ "build", "src", "extra" });
    try expectUsageError("tool: unexpected argument \"--bogus\"\n" ++ usage_stdin, &.{"--bogus"});
}

test "dispatch: a flag without its value reports the command usage" {
    const expectUsageError = @import("tests/dispatch.zig").expectUsageError;

    const usage_fetch = "usage: tool fetch <url> --token <secret>\n";

    try expectUsageError("tool fetch: \"--token\" requires a value\n" ++ usage_fetch, &.{ "fetch", "host", "--token" });
}

test "dispatch: a missing required flag reports the flag and its hint" {
    const expectUsageError = @import("tests/dispatch.zig").expectUsageError;

    try expectUsageError("tool fetch: --token is required (see TOOL_TOKEN)\n", &.{ "fetch", "host" });
}

test "dispatch: a missing required positional reports only the command usage" {
    const expectUsageError = @import("tests/dispatch.zig").expectUsageError;

    const usage_fetch = "usage: tool fetch <url> --token <secret>\n";

    try expectUsageError(usage_fetch, &.{ "fetch", "--token=abc" });
}

test "dispatch prints literal braces in help and diagnostics" {
    const command = @import("command.zig").command;

    const Key = struct {
        key: []const u8,

        fn run(_: void, _: @This()) !void {}
    };

    const root = command(Key, .{
        .name = "",
        .positionals = .{.{ .field = .key, .label = "<{key}>" }},
        .run = Key.run,
    });
    const tool = app(void, .{ .name = "tool", .commands = .{}, .default = root, .root = root, .help_result = {} });

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();

    try tool.dispatch({}, &out.writer, &err.writer, &.{"--help"});

    try std.testing.expectEqualStrings("usage: tool <{key}>\nusage: tool --help\n", out.written());
    try std.testing.expectEqualStrings("", err.written());

    try std.testing.expectError(error.UsageReported, tool.dispatch({}, &out.writer, &err.writer, &.{}));
    try std.testing.expectEqualStrings("usage: tool <{key}>\n", err.written());
}
