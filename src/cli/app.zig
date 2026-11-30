const build_options = @import("build_options");
const cli = @import("cli");

const check = @import("check.zig");
const daemon = @import("daemon.zig");
const facts = @import("facts.zig");
const test_rules = @import("test_rules.zig");
const lint_stdin = @import("lint_stdin.zig");
const new_rule = @import("new_rule.zig");
const query = @import("query.zig");
const stop = @import("stop.zig");

const Env = @import("env.zig").Env;
const Exit = @import("exit.zig").Exit;

const app = cli.app(Exit, .{
    .name = "kata",
    .help_result = Exit.clean,
    .commands = .{
        daemon.command,
        check.command,
        facts.command,
        test_rules.command,
        query.command,
        stop.command,
        new_rule.command,
    },
    .default = daemon.command,
    .root = lint_stdin.command,
    .leading_flags = .{
        .{ .name = "version", .run = printVersion },
    },
});

pub fn dispatch(env: Env, argv: []const [:0]const u8) !Exit {
    return app.dispatch(env, env.stdout, env.stderr, argv);
}

fn printVersion(env: Env) !Exit {
    try env.stdout.writeAll(build_options.version ++ "\n");
    try env.stdout.flush();

    return .clean;
}

test "dispatch: help prints usage on stdout before validation or execution" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    const usage_check = "usage: kata check [path] [--json|--text|--sarif] [--fix|--fix-unsafe] [--baseline <ref>]\n";
    const usage_daemon = "usage: kata daemon [--root <dir>]\n";
    const usage_query = "usage: kata query '<kata rule>' [path] --lang <ts|tsx|go|zig> [--json|--text|--sarif]\n";
    const usage_lint_stdin = "usage: kata --lang <ts|tsx|go|zig> [--filename <path>] < source\n" ++
        "usage: kata --filename <path> < source  (infer language from the file extension)\n";
    const usage_all = @embedFile("../tests/cli/help.txt");

    const Case = struct { argv: []const [:0]const u8, usage: []const u8 };
    for ([_]Case{
        .{ .argv = &.{"--help"}, .usage = usage_all },
        .{ .argv = &.{ "check", "--help" }, .usage = usage_check },
        .{ .argv = &.{ "query", "--help" }, .usage = usage_query },
        .{ .argv = &.{ "daemon", "--root", "missing", "--help" }, .usage = usage_daemon },
        .{ .argv = &.{ "--lang=go", "--help" }, .usage = usage_lint_stdin },
    }) |case| {
        var terminal: TestEnv = .init("");
        defer terminal.deinit();

        try std.testing.expectEqual(Exit.clean, try dispatch(terminal.env(), case.argv));
        try std.testing.expectEqualStrings(case.usage, terminal.out.written());
        try std.testing.expectEqualStrings("", terminal.err.written());
    }
}

test "dispatch: --version prints the build version" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    var terminal: TestEnv = .init("");
    defer terminal.deinit();

    try std.testing.expectEqual(Exit.clean, try dispatch(terminal.env(), &.{"--version"}));
    try std.testing.expectEqualStrings(build_options.version ++ "\n", terminal.out.written());
}

test "dispatch: only a leading --version takes precedence over the other arguments" {
    const std = @import("std");
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    const usage_check = "usage: kata check [path] [--json|--text|--sarif] [--fix|--fix-unsafe] [--baseline <ref>]\n";
    const usage_lint_stdin = "usage: kata --lang <ts|tsx|go|zig> [--filename <path>] < source\n" ++
        "usage: kata --filename <path> < source  (infer language from the file extension)\n";

    var terminal: TestEnv = .init("");
    defer terminal.deinit();

    try std.testing.expectEqual(Exit.clean, try dispatch(terminal.env(), &.{ "--version", "check", "--unknown" }));
    try std.testing.expectEqualStrings(build_options.version ++ "\n", terminal.out.written());
    try std.testing.expectEqualStrings("", terminal.err.written());

    try expectUsageError("kata check: unexpected argument \"--version\"\n" ++ usage_check, &.{ "check", "--version" });
    try expectUsageError("kata: unexpected argument \"--version\"\n" ++ usage_lint_stdin, &.{ "--lang=go", "--version" });
}

test "dispatch: an unknown subcommand lists the usage of every command" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    const usage_all = @embedFile("../tests/cli/help.txt");

    try expectUsageError(
        "unknown subcommand: \"bogus\"\n" ++ usage_all,
        &.{"bogus"},
    );
}

test "dispatch: an unexpected argument names the command and shows its usage" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    const usage_check = "usage: kata check [path] [--json|--text|--sarif] [--fix|--fix-unsafe] [--baseline <ref>]\n";
    const usage_daemon = "usage: kata daemon [--root <dir>]\n";
    const usage_facts = "usage: kata facts <file>\n";
    const usage_test = "usage: kata test <rules-dir>\n";
    const usage_stop = "usage: kata stop\n";
    const usage_new_rule = "usage: kata new-rule <ts|tsx|go|zig> <rule-id>\n";

    try expectUsageError("kata check: unexpected argument \"--format\"\n" ++ usage_check, &.{ "check", "--format", "json" });
    try expectUsageError("kata check: unexpected argument \"b.ts\"\n" ++ usage_check, &.{ "check", "a.ts", "b.ts" });
    try expectUsageError("kata daemon: unexpected argument \"extra\"\n" ++ usage_daemon, &.{ "daemon", "extra" });
    try expectUsageError("kata facts: unexpected argument \"--lang\"\n" ++ usage_facts, &.{ "facts", "--lang", "ts" });
    try expectUsageError("kata test: unexpected argument \"--verbose\"\n" ++ usage_test, &.{ "test", "--verbose" });
    try expectUsageError("kata stop: unexpected argument \"now\"\n" ++ usage_stop, &.{ "stop", "now" });
    try expectUsageError("kata new-rule: unexpected argument \"extra\"\n" ++ usage_new_rule, &.{ "new-rule", "ts", "id", "extra" });
}

test "dispatch: an unquoted query shows the quoted usage" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    const usage_query = "usage: kata query '<kata rule>' [path] --lang <ts|tsx|go|zig> [--json|--text|--sarif]\n";

    try expectUsageError(
        "kata query: unexpected argument \"@match)\"\n" ++ usage_query,
        &.{ "query", "((comment)", ".", "@match)", "--lang=ts" },
    );
}

test "dispatch: a flag without its value names the flag" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    const usage_check = "usage: kata check [path] [--json|--text|--sarif] [--fix|--fix-unsafe] [--baseline <ref>]\n";
    const usage_daemon = "usage: kata daemon [--root <dir>]\n";
    const usage_query = "usage: kata query '<kata rule>' [path] --lang <ts|tsx|go|zig> [--json|--text|--sarif]\n";

    try expectUsageError("kata check: \"--baseline\" requires a value\n" ++ usage_check, &.{ "check", "--baseline" });
    try expectUsageError("kata check: \"--baseline\" requires a value\n" ++ usage_check, &.{ "check", "--baseline", "--json", "src/" });
    try expectUsageError("kata daemon: \"--root\" requires a value\n" ++ usage_daemon, &.{ "daemon", "--root" });
    try expectUsageError("kata query: \"--lang\" requires a value\n" ++ usage_query, &.{ "query", "rule", "--lang" });
}

test "dispatch: a missing required argument shows the usage" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    const usage_facts = "usage: kata facts <file>\n";
    const usage_test = "usage: kata test <rules-dir>\n";
    const usage_query = "usage: kata query '<kata rule>' [path] --lang <ts|tsx|go|zig> [--json|--text|--sarif]\n";
    const usage_new_rule = "usage: kata new-rule <ts|tsx|go|zig> <rule-id>\n";

    try expectUsageError(usage_facts, &.{"facts"});
    try expectUsageError(usage_test, &.{"test"});
    try expectUsageError(usage_query, &.{ "query", "--lang=ts" });
    try expectUsageError(usage_new_rule, &.{ "new-rule", "ts" });
}

test "dispatch: a leading flag selects stdin linting" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    const usage_lint_stdin = "usage: kata --lang <ts|tsx|go|zig> [--filename <path>] < source\n" ++
        "usage: kata --filename <path> < source  (infer language from the file extension)\n";

    try expectUsageError("kata: unexpected argument \"--bogus\"\n" ++ usage_lint_stdin, &.{ "--lang=ts", "--bogus" });
    try expectUsageError("kata: unexpected argument \"a.ts\"\n" ++ usage_lint_stdin, &.{ "--lang=ts", "a.ts" });
    try expectUsageError("cannot infer language from extension \".rs\"\n", &.{"--filename=main.rs"});
}

test "dispatch: valid arguments reach the command" {
    const expectUsageError = @import("../tests/cli/dispatch.zig").expectUsageError;

    try expectUsageError("unknown language: \"rust\" (expected ts, tsx, go, or zig)\n", &.{ "new-rule", "rust", "no-unsafe" });
    try expectUsageError("kata query: --lang is required (expected ts, tsx, go, or zig)\n", &.{ "query", "rule" });
}
