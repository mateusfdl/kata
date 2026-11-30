const std = @import("std");

const cli = @import("cli");
const fs = @import("../fs.zig");
const lint = @import("engine");
const output = @import("output.zig");

const Env = @import("env.zig").Env;
const Exit = @import("exit.zig").Exit;

const language = lint.language;
const rule = lint.rule;

pub const Args = struct {
    lang: []const u8,
    id: []const u8,
};

pub const command = cli.command(Args, .{
    .name = "new-rule",
    .positionals = .{
        .{ .field = .lang, .label = "<" ++ language.pipe_list ++ ">" },
        .{ .field = .id, .label = "<rule-id>" },
    },
    .run = execute,
});

pub fn execute(env: Env, parsed: Args) !Exit {
    const arena = env.arena;
    const id = parsed.id;

    const lang = language.Name.fromString(parsed.lang) orelse
        return output.usage(env.stderr, "unknown language: \"{s}\" (expected " ++ language.supported_list ++ ")\n", .{parsed.lang});

    if (!rule.isValidId(id))
        return output.usage(env.stderr, "invalid rule id: \"{s}\" (must match [A-Za-z0-9_-]+)\n", .{id});

    const root = (try fs.config.resolveUserRules(arena, env.environ)) orelse
        return output.usage(env.stderr, "cannot resolve user rules directory: set XDG_CONFIG_HOME or HOME\n", .{});

    const lang_dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, lang.toString() });
    const file_path = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ lang_dir, id, fs.rules.kata_suffix });
    const body = try renderTemplate(arena, lang, id);

    fs.rules.createNew(env.io, lang_dir, file_path, body) catch |err| switch (err) {
        error.PathAlreadyExists => return output.usage(env.stderr, "path already exists: {s}\n", .{file_path}),
        else => return output.failure(env.stderr, "write rule {s}: {s}\n", .{ file_path, @errorName(err) }),
    };

    try env.stdout.print("{s}\nadd '{s}:' under 'rules: {s}:' in rules.yaml to activate it\n", .{ file_path, id, lang.toString() });
    try env.stdout.flush();

    return .clean;
}

fn renderTemplate(arena: std.mem.Allocator, lang: language.Name, id: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\rule {s} {{
        \\  lang {s}
        \\  match identifier @match
        \\  emit @match {{ message "TODO: explain why this is bad" }}
        \\}}
        \\
    , .{ id, lang.toString() });
}

test "new-rule: writes the kata template under the user rules dir" {
    const Home = @import("../tests/cli/home.zig").Home;

    const rule_path = "kata/rules/ts/no-throw-literal.kata";

    var home = try Home.init();
    defer home.deinit();

    const outcome = execute(home.cli.env(), .{ .lang = "ts", .id = "no-throw-literal" });

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings(
        \\rule no-throw-literal {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "TODO: explain why this is bad" }
        \\}
        \\
    , try home.read(rule_path));

    const expected = try std.fmt.allocPrint(
        home.cli.arena.allocator(),
        "{s}/{s}\nadd 'no-throw-literal:' under 'rules: ts:' in rules.yaml to activate it\n",
        .{ home.cli.environ.get("XDG_CONFIG_HOME").?, rule_path },
    );
    try std.testing.expectEqualStrings(expected, home.cli.out.written());
}

test "new-rule: refuses to overwrite an existing rule" {
    const Home = @import("../tests/cli/home.zig").Home;

    const rule_path = "kata/rules/ts/no-throw-literal.kata";

    var home = try Home.init();
    defer home.deinit();

    try home.tmp.dir.createDirPath(std.testing.io, "kata/rules/ts");
    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = rule_path, .data = "original\n" });

    const outcome = execute(home.cli.env(), .{ .lang = "ts", .id = "no-throw-literal" });

    try std.testing.expectError(error.UsageReported, outcome);
    const expected = try std.fmt.allocPrint(
        home.cli.arena.allocator(),
        "path already exists: {s}/{s}\n",
        .{ home.cli.environ.get("XDG_CONFIG_HOME").?, rule_path },
    );
    try std.testing.expectEqualStrings(expected, home.cli.err.written());
    try std.testing.expectEqualStrings("original\n", try home.read(rule_path));
}

test "new-rule: rejects unknown languages without writing a file" {
    const Home = @import("../tests/cli/home.zig").Home;

    var home = try Home.init();
    defer home.deinit();

    const outcome = execute(home.cli.env(), .{ .lang = "rust", .id = "no-unsafe" });

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("unknown language: \"rust\" (expected ts, tsx, go, or zig)\n", home.cli.err.written());
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.openDir(std.testing.io, "kata", .{}));
}

test "new-rule: rejects invalid rule ids" {
    const Home = @import("../tests/cli/home.zig").Home;

    var home = try Home.init();
    defer home.deinit();

    const outcome = execute(home.cli.env(), .{ .lang = "ts", .id = "no.dots" });

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("invalid rule id: \"no.dots\" (must match [A-Za-z0-9_-]+)\n", home.cli.err.written());
}

test "new-rule: fails clearly when no user rules dir is resolvable" {
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;

    var terminal: TestEnv = .init("");
    defer terminal.deinit();

    const outcome = execute(terminal.env(), .{ .lang = "ts", .id = "no-foo" });

    try std.testing.expectError(error.UsageReported, outcome);
    try std.testing.expectEqualStrings("cannot resolve user rules directory: set XDG_CONFIG_HOME or HOME\n", terminal.err.written());
}
