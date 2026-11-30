const std = @import("std");

const cli = @import("cli");
const endpoint = @import("daemon_endpoint.zig");
const lint = @import("engine");
const output = @import("output.zig");
const server = @import("../server.zig");

const LintSetup = @import("lint_setup.zig").LintSetup;
const Env = @import("env.zig").Env;
const Exit = @import("exit.zig").Exit;

const language = lint.language;
const linting = server.linting;

pub const Args = struct {
    lang: ?[]const u8 = null,
    filename: ?[]const u8 = null,
};

const lang_flag = .{ .name = "lang", .field = .lang, .label = "<" ++ language.pipe_list ++ ">" };
const filename_flag = .{ .name = "filename", .field = .filename, .label = "<path>" };

pub const command = cli.command(Args, .{
    .name = "",
    .flags = .{ lang_flag, filename_flag },
    .usage_forms = .{
        cli.flagLabel(lang_flag) ++ " [" ++ cli.flagLabel(filename_flag) ++ "] < source",
        cli.flagLabel(filename_flag) ++ " < source  (infer language from the file extension)",
    },
    .run = execute,
});

pub fn execute(env: Env, parsed: Args) !Exit {
    const input = try readInput(env, parsed);

    if (daemonReport(env, input)) |rendered| return report(env, rendered);

    var lint_setup = try LintSetup.load(env, input.filename);
    defer lint_setup.deinit();
    const ctx = lint_setup.ctx;

    if (ctx.resolved.daemon_autostart) endpoint.autostart(env);

    return lintLocally(env, try lint_setup.lintContext(env), input);
}

pub fn readInput(env: Env, parsed: Args) !linting.Input {
    const explicit_lang = parsed.lang orelse "";
    const filename = parsed.filename orelse "";

    const lang = switch (language.resolve(explicit_lang, filename)) {
        .ok => |n| n,
        .missing => return output.usage(env.stderr, "missing --lang (or provide --filename with a known extension)\n", .{}),
        .unknown_extension => |ext| return output.usage(env.stderr, "cannot infer language from extension \"{s}\"\n", .{ext}),
        .unsupported_language => |unsupported| return output.failure(env.stderr, "lint: unsupported language: \"{s}\"\n", .{unsupported}),
    };

    const source = env.stdin.allocRemaining(env.arena, .unlimited) catch |err|
        return output.internal(env.stderr, "read stdin", err);

    return .{
        .language = lang,
        // an empty --filename= means that the source has no file.
        .filename = if (filename.len > 0) filename else null,
        .source = source,
    };
}

/// Lint without a daemon, through the same pipeline that the daemon runs.
pub fn lintLocally(env: Env, ctx: linting.Context, input: linting.Input) !Exit {
    if (!try ctx.policy.engine.prewarmOrReport("kata", env.stderr)) return error.InternalReported;

    const rendered = linting.run(ctx, env.arena, input) catch |err|
        return output.failure(env.stderr, "kata: {s}\n", .{linting.failureMessage(err)});
    return report(env, rendered);
}

fn report(env: Env, rendered: lint.diagnostic.Report) !Exit {
    writeReport(env.stdout, rendered) catch |err|
        return output.internal(env.stderr, "encode report", err);

    return if (rendered.clean) .clean else .violations;
}

fn writeReport(stdout: *std.Io.Writer, rendered: lint.diagnostic.Report) !void {
    try std.json.Stringify.value(rendered, .{ .whitespace = .indent_2 }, stdout);
    try stdout.writeAll("\n");
    try stdout.flush();
}

// A daemon that cannot be reached is not a failure: the caller lints locally.
fn daemonReport(env: Env, input: linting.Input) ?lint.diagnostic.Report {
    const socket_path = endpoint.socketPath(env) catch return null;

    return server.client.lint(env.io, env.arena, socket_path, input);
}

test "lint stdin: grammar maps every flag to its option" {
    try std.testing.expectEqualDeep(
        command.Result{ .ok = .{ .lang = "ts", .filename = "src/a.ts" } },
        command.parse(&.{ "--lang=ts", "--filename", "src/a.ts" }),
    );
}

test "lint stdin: clean source reports clean" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const Report = @import("../tests/cli/stdin_report.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var terminal: TestEnv = .init("const x: string = \"ok\";");
    defer terminal.deinit();
    const input = try readInput(terminal.env(), .{ .lang = "ts" });
    const outcome = lintLocally(terminal.env(), fixtures.context(fixture), input);

    try std.testing.expectEqual(Exit.clean, try outcome);

    const parsed = try std.json.parseFromSlice(Report, gpa, terminal.out.written(), .{});
    defer parsed.deinit();

    try std.testing.expect(parsed.value.clean);
    try std.testing.expectEqualStrings("ts", parsed.value.language);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.diagnostics.len);
}

test "lint stdin: violation reports violations" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const Report = @import("../tests/cli/stdin_report.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var terminal: TestEnv = .init("const x = (foo[0] as any).bar;");
    defer terminal.deinit();
    const input = try readInput(terminal.env(), .{ .lang = "ts" });
    const outcome = lintLocally(terminal.env(), fixtures.context(fixture), input);

    try std.testing.expectEqual(Exit.violations, try outcome);

    const parsed = try std.json.parseFromSlice(Report, gpa, terminal.out.written(), .{});
    defer parsed.deinit();

    try std.testing.expect(!parsed.value.clean);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.diagnostics.len);
    try std.testing.expectEqualStrings("no-as-any", parsed.value.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings("as any is not allowed", parsed.value.diagnostics[0].message);
    try std.testing.expectEqualStrings("error", parsed.value.diagnostics[0].severity);
    try std.testing.expectEqual(false, parsed.value.diagnostics[0].demoted);
    try std.testing.expectEqualStrings("f8442f8df97b699227020f1ca99a3d34007e51a6f4a3934089158471a8f2963b", parsed.value.diagnostics[0].fingerprint);
}

test "lint stdin: --filename infers language" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const Report = @import("../tests/cli/stdin_report.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var terminal: TestEnv = .init("const x = foo as any;");
    defer terminal.deinit();
    const input = try readInput(terminal.env(), .{ .filename = "/tmp/foo.tsx" });
    const outcome = lintLocally(terminal.env(), fixtures.context(fixture), input);

    try std.testing.expectEqual(Exit.violations, try outcome);

    const parsed = try std.json.parseFromSlice(Report, gpa, terminal.out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("tsx", parsed.value.language);
}

test "lint stdin: missing --lang is a usage error" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    var terminal: TestEnv = .init("x");
    defer terminal.deinit();
    const outcome = readInput(terminal.env(), .{});

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("missing --lang (or provide --filename with a known extension)\n", terminal.err.written());
}

test "lint stdin: unsupported --lang is an internal error" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    var terminal: TestEnv = .init("print('hi')");
    defer terminal.deinit();
    const outcome = readInput(terminal.env(), .{ .lang = "python" });

    try std.testing.expectError(error.InternalReported, outcome);
    try std.testing.expectEqualStrings("lint: unsupported language: \"python\"\n", terminal.err.written());
}

test "lint stdin: unknown extension is a usage error" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    var terminal: TestEnv = .init("fn main() {}");
    defer terminal.deinit();
    const outcome = readInput(terminal.env(), .{ .filename = "foo.rs" });

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("cannot infer language from extension \".rs\"\n", terminal.err.written());
}

test "lint stdin: caps a flooding rule and stays unclean" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const Report = @import("../tests/cli/stdin_report.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var ctx = fixtures.context(fixture);
    ctx.policy.resolved.max_matches_per_file = 1;

    var terminal: TestEnv = .init("const a = v as any;\n" ++
        "const b = v as any;\n" ++
        "const c = v as any;\n" ++
        "const d = v as any;\n" ++
        "const e = v as any;\n");
    defer terminal.deinit();
    const input = try readInput(terminal.env(), .{ .lang = "ts" });
    const outcome = lintLocally(terminal.env(), ctx, input);

    try std.testing.expectEqual(Exit.violations, try outcome);

    const parsed = try std.json.parseFromSlice(Report, gpa, terminal.out.written(), .{});
    defer parsed.deinit();

    try std.testing.expect(!parsed.value.clean);
    try std.testing.expectEqual(@as(usize, 4), parsed.value.diagnostics.len);
    try std.testing.expectEqual(false, parsed.value.diagnostics[0].capped);
    try std.testing.expectEqual(true, parsed.value.diagnostics[3].capped);
    try std.testing.expectEqualStrings(
        "rule no-as-any fired 5 times in this file; showing 3, suppressed 2; a flood usually means a broken pattern or wrong scope",
        parsed.value.diagnostics[3].message,
    );
}

test "lint stdin: demotes an error matching the file on disk to warn" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const Report = @import("../tests/cli/stdin_report.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const a = x as any;\n" });

    const filename = try project.path("a.ts");

    var ctx = fixtures.context(fixture);
    ctx.policy.resolved.warn_on_existing_errors = true;

    var terminal: TestEnv = .init("const a = x as any;\n");
    defer terminal.deinit();
    const input = try readInput(terminal.env(), .{ .filename = filename });
    const outcome = lintLocally(terminal.env(), ctx, input);

    const parsed = try std.json.parseFromSlice(Report, gpa, terminal.out.written(), .{});
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.value.diagnostics.len);
    try std.testing.expectEqualStrings("warn", parsed.value.diagnostics[0].severity);
    try std.testing.expectEqual(true, parsed.value.diagnostics[0].demoted);
    try std.testing.expect(parsed.value.clean);
    try std.testing.expectEqual(Exit.clean, try outcome);
}
