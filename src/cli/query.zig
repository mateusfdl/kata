const std = @import("std");

const cli = @import("cli");
const analysis = @import("analysis.zig");
const dsl = @import("dsl");
const lint = @import("engine");
const output = @import("output.zig");
const report_flags = @import("report_flags.zig");
const reports = @import("../reports.zig");

const Env = @import("env.zig").Env;
const Exit = @import("exit.zig").Exit;

const Engine = lint.Engine;
const language = lint.language;

const rule_id = "query";

pub const Args = struct {
    text: []const u8,
    target: []const u8 = ".",
    lang: []const u8,
    format: reports.Format = .pretty,
};

pub const command = cli.command(Args, .{
    .name = "query",
    .positionals = .{
        .{ .field = .text, .label = "'<kata rule>'" },
        .{ .field = .target, .label = "path" },
    },
    .flags = .{
        .{
            .name = "lang",
            .field = .lang,
            .label = "<" ++ language.pipe_list ++ ">",
            .hint = " (expected " ++ language.supported_list ++ ")",
        },
    } ++ report_flags.format,
    .run = execute,
});

pub fn execute(env: Env, parsed: Args) !Exit {
    var langs: std.EnumSet(language.Name) = .initEmpty();
    var tokens = std.mem.splitScalar(u8, parsed.lang, ',');
    while (tokens.next()) |token| {
        langs.insert(language.Name.fromString(token) orelse
            return output.usage(env.stderr, "kata query: unsupported language: \"{s}\" (expected " ++ language.supported_list ++ ")\n", .{token}));
    }

    var rule_set: lint.RuleSet = .{ .allocator = env.gpa };
    defer rule_set.deinit();

    var each_lang = langs.iterator();
    while (each_lang.next()) |lang| try rule_set.append(lang, .{ .id = rule_id, .source = parsed.text });

    var engine = Engine.init(env.gpa, &rule_set, dsl.engine_compiler.ruleCompiler(), &.{});
    defer engine.deinit();

    // the rule text is an argument, so a rule that does not compile is a usage error.
    const analysis_command: analysis.Command = .{ .name = command.name, .rules_failure = error.UsageReported };

    return analysis.report(env, &engine, analysis_command, .{ .target = parsed.target }, parsed.format);
}

test "query: grammar maps every flag to its option" {
    try std.testing.expectEqualDeep(
        command.Result{ .ok = .{ .text = "rule", .target = "src", .lang = "ts,tsx", .format = .json } },
        command.parse(&.{ "--lang", "ts,tsx", "rule", "src", "--json" }),
    );
    try std.testing.expectEqualDeep(
        command.Result{ .ok = .{ .text = "rule", .lang = "go", .format = .sarif } },
        command.parse(&.{ "rule", "--lang=go", "--sarif" }),
    );
    try std.testing.expectEqualDeep(
        command.Result{ .ok = .{ .text = "rule", .lang = "go", .format = .text } },
        command.parse(&.{ "rule", "--text", "--lang=go" }),
    );
}

test "query: unsupported language in a list is usage" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    const as_any_query = @embedFile("../tests/cli/rules/as-any-query.kata");

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = execute(terminal.env(), .{ .text = as_any_query, .target = ".", .lang = "ts,python" });

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("kata query: unsupported language: \"python\" (expected ts, tsx, go, or zig)\n", terminal.err.written());
}

test "query: missing --lang is usage" {
    try std.testing.expectEqualDeep(
        command.Result{ .invalid = .{ .missing_flag = "--lang is required (expected ts, tsx, go, or zig)" } },
        command.parse(&.{"rule"}),
    );
}

test "query: file errors identify the query command" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const as_any_query = @embedFile("../tests/cli/rules/as-any-query.kata");

    const project = try TmpProject.init();
    defer project.deinit();
    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const target = try project.path("missing.ts");

    try std.testing.expectError(error.InternalReported, execute(terminal.env(), .{
        .text = as_any_query,
        .target = target,
        .lang = "ts",
    }));
    try std.testing.expectEqualStrings("query: FileNotFound\n", terminal.err.written());
    try std.testing.expectEqualStrings("", terminal.out.written());
}

test "query: invalid query text is usage" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = execute(terminal.env(), .{
        .text =
        \\rule query {
        \\  lang ts
        \\  match nonexistent_node @match
        \\  emit @match { message "x" }
        \\}
        ,
        .target = ".",
        .lang = "ts",
    });

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("kata: rule ts/query: node kind or field is invalid for the grammar\n", terminal.err.written());
}
