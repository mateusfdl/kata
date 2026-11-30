const std = @import("std");

const fs = @import("../fs.zig");
const lint = @import("engine");
const output = @import("output.zig");
const check_report = @import("check_report.zig");
const reports = @import("../reports.zig");
const sources = @import("../sources.zig");

const Baseline = @import("baseline.zig").Baseline;
const Env = @import("env.zig").Env;
const Exit = @import("exit.zig").Exit;
const FileDiagnostics = @import("file_diagnostics.zig").FileDiagnostics;
const Engine = lint.Engine;
const language = lint.language;
const CheckReport = check_report.CheckReport;
const Diagnostic = lint.diagnostic.Diagnostic;

/// What differs between the commands that report on a target.
pub const Command = struct {
    name: []const u8,
    rules_failure: error{ UsageReported, InternalReported },
};

pub fn report(env: Env, engine: *Engine, command: Command, opts: Options, format: reports.Format) !Exit {
    if (!try engine.prewarmOrReport("kata", env.stderr)) return command.rules_failure;

    var reporter = reports.Reporter.init(env.gpa, format, env.stdout, env.color);
    defer reporter.deinit();

    return run(env.io, env.gpa, engine, opts, &reporter) catch |err| switch (err) {
        error.UnsupportedTarget => output.usage(env.stderr, "cannot infer language from \"{s}\"\n", .{opts.target}),
        else => output.internal(env.stderr, command.name, err),
    };
}

pub const Options = struct {
    target: []const u8,
    project_rules: []const lint.project_rule.ProjectRule = &.{},
    max_matches: u32 = (sources.config.Resolved{}).max_matches_per_file,
    baseline: ?Baseline = null,
    fixing: ?Fixing = null,
    cache: ?fs.clean_file_cache.Handle = null,
};

pub const Fixing = struct {
    policy: Engine.FixPolicy,
    stderr: *std.Io.Writer,

    /// Applies the fixes of the policy to the file on disk and returns the
    /// diagnostics that remain in the fixed source.
    fn apply(
        fixing: Fixing,
        io: std.Io,
        arena: *std.heap.ArenaAllocator,
        project: *lint.Project,
        lang: language.Name,
        source: []const u8,
        path: []const u8,
    ) !FileDiagnostics {
        const result = try project.engine.fix(arena, source, lang, path, fixing.policy);

        if (result.status == .syntax_error) {
            try fixing.stderr.print("kata check: fix for [{s}] introduces a syntax error in {s}\n", .{
                try std.mem.join(arena.allocator(), ", ", result.rule_ids),
                path,
            });
            try fixing.stderr.flush();
        }

        if (result.changed) try fs.source.write(io, path, result.source);
        const current = if (result.changed) result.source else source;

        try project.replace(current, lang, path);

        return FileDiagnostics.init(arena.allocator(), path, lang, current, result.diagnostics);
    }
};

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    engine: *Engine,
    opts: Options,
    reporter: *reports.Reporter,
) !Exit {
    const stat = try fs.source.statTarget(io, opts.target);

    var project = try lint.Project.init(gpa, engine, opts.project_rules);
    defer project.deinit();

    var shown: CheckReport = .init(gpa, reporter, engine.settings, opts.max_matches);
    defer shown.deinit();

    const files: FileCheck = .{
        .io = io,
        .gpa = gpa,
        .project = &project,
        .baseline = opts.baseline,
        .operation = Operation.prepare(opts, &project),
        .shown = &shown,
    };

    switch (stat.kind) {
        .directory => {
            var walker = try fs.source.Walker.open(io, gpa, opts.target);
            defer walker.deinit();

            while (try walker.next()) |file| try files.check(file);
        },
        .file => try files.checkPath(opts.target),
        else => return error.UnsupportedTarget,
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    return if (try shown.finish(arena, try projectFiles(arena, io, &project))) .violations else .clean;
}

const Operation = union(enum) {
    /// The handle remembers which file contents had no diagnostics, so that a
    /// later run can skip them.
    inspect: ?fs.clean_file_cache.Handle,
    fix: Fixing,

    /// A clean verdict holds for one file alone. A run that rewrites files or
    /// reads other files to judge this one cannot use it.
    fn prepare(opts: Options, project: *const lint.Project) Operation {
        if (opts.fixing) |fixing| return .{ .fix = fixing };
        if (project.hasCrossFileRules()) return .{ .inspect = null };

        return .{ .inspect = opts.cache };
    }

    fn analyze(
        operation: Operation,
        io: std.Io,
        arena: *std.heap.ArenaAllocator,
        project: *lint.Project,
        lang: language.Name,
        source: []const u8,
        path: []const u8,
    ) !FileDiagnostics {
        const allocator = arena.allocator();

        switch (operation) {
            .fix => |fixing| return fixing.apply(io, arena, project, lang, source, path),
            .inspect => |cache| {
                const clean = cache orelse
                    return FileDiagnostics.init(allocator, path, lang, source, try project.lint(allocator, source, lang, path));

                const entry = clean.entry(.{ .language = lang, .source = source, .path = path });
                if (entry.isClean(io)) return FileDiagnostics.init(allocator, path, lang, source, &.{});

                const diagnostics = try project.lint(allocator, source, lang, path);
                if (diagnostics.len == 0) entry.markClean(io);

                return FileDiagnostics.init(allocator, path, lang, source, diagnostics);
            },
        }
    }
};

/// Lints one file at a time and hands the result to the check report.
const FileCheck = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    project: *lint.Project,
    baseline: ?Baseline,
    operation: Operation,
    shown: *CheckReport,

    fn checkPath(files: FileCheck, path: []const u8) !void {
        const lang = fs.source.languageOf(path) orelse return error.UnsupportedTarget;

        const source = try fs.source.read(files.io, files.gpa, path);
        defer files.gpa.free(source);

        try files.check(.{ .language = lang, .source = source, .path = path });
    }

    fn check(files: FileCheck, file: fs.source.File) !void {
        if (try fs.rules.isFixturePath(files.io, file.path)) return;

        var arena_state = std.heap.ArenaAllocator.init(files.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const linted = try files.operation.analyze(files.io, &arena_state, files.project, file.language, file.source, file.path);
        if (files.baseline) |*baseline| try baseline.demote(arena, files.project.engine, linted);
        try files.shown.file(arena, linted);
    }
};

/// The violations of the project rules, one entry per file, each with the
/// fingerprints of its diagnostics.
fn projectFiles(arena: std.mem.Allocator, io: std.Io, project: *const lint.Project) ![]const check_report.ProjectFileViolations {
    // the engine returns the violations ordered by path.
    var rest: []const lint.project_rule.Violation = try project.diagnostics(arena, null);

    var files: std.ArrayList(check_report.ProjectFileViolations) = .empty;
    while (rest.len > 0) {
        const path = rest[0].path;

        var count: usize = 1;
        while (count < rest.len and std.mem.eql(u8, path, rest[count].path)) count += 1;

        const diagnostics = try arena.alloc(Diagnostic, count);
        for (rest[0..count], diagnostics) |violation, *d| d.* = violation.diagnostic;
        rest = rest[count..];

        try lint.fingerprint.assign(arena, path, try fs.source.read(io, arena, path), diagnostics);
        try files.append(arena, .{ .path = path, .diagnostics = diagnostics });
    }

    return files.items;
}

test "check: run skips .git and gitignored folders" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    const violating = "const x = foo as any;\n";
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = violating });
    try project.tmp.dir.createDirPath(io, "node_modules");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "node_modules/dep.ts", .data = violating });
    try project.tmp.dir.createDirPath(io, ".git");
    try project.tmp.dir.writeFile(io, .{ .sub_path = ".git/hook.ts", .data = violating });
    try project.tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "node_modules\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "a.ts") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, written, "node_modules"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, written, ".git"));
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 1 files, 1 violations, 0 warnings") != null);
}

test "check: rule fixtures are skipped while other tests dirs are linted" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    const violating = "const x = foo as any;\n";
    try project.tmp.dir.createDirPath(io, "ts+tsx/tests");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/no-as-any.kata", .data = "rule no-as-any {}\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/tests/no-as-any.ts", .data = violating });
    try project.tmp.dir.createDirPath(io, "src/tests");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "src/tests/app.ts", .data = violating });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "src/tests/app.ts") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, written, "ts+tsx/tests/no-as-any.ts"));
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 1 files, 1 violations, 0 warnings") != null);
}

test "check: warn severity counts separately and exits clean" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const warn_rule =
        \\rule no-as-any {
        \\  lang ts
        \\  severity warn
        \\  match as_expression @match {
        \\    child: predefined_type @t
        \\  }
        \\  where { text(@t) == "any" }
        \\  emit @match { message "as any is not allowed" }
        \\}
    ;
    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", warn_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = foo as any;\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    try std.testing.expectEqual(Exit.clean, outcome);
    const expected = try std.fmt.allocPrint(
        gpa,
        "{s}/a.ts:1:11 warn [no-as-any] as any is not allowed\nchecked 1 files, 0 violations, 1 warnings\n",
        .{project.root},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "check: interleaved rules report in source position order" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const aaa_const_rule =
        \\rule aaa-const {
        \\  lang ts
        \\  match lexical_declaration @match
        \\  emit @match { message "declaration" }
        \\}
    ;
    const zzz_call_rule =
        \\rule zzz-call {
        \\  lang ts
        \\  match call_expression @match
        \\  emit @match { message "call" }
        \\}
    ;
    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "aaa-const", aaa_const_rule);
    defer fixture.deinit();
    try fixture.add(.ts, "zzz-call", zzz_call_rule);

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "foo();\nconst x = 1;\nbar();\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const expected = try std.fmt.allocPrint(
        gpa,
        "{s}/a.ts:1:1 [zzz-call] call\n" ++
            "{s}/a.ts:2:1 [aaa-const] declaration\n" ++
            "{s}/a.ts:3:1 [zzz-call] call\n" ++
            "checked 1 files, 3 violations, 0 warnings\n",
        .{ project.root, project.root, project.root },
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "check: project rules report cross-file violations" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.writeFile(io, .{ .sub_path = "user-repository.ts", .data = "export class UserRepository {\n  find(id: number) {}\n}\n" });
    try project.tmp.dir.writeFile(io, .{
        .sub_path = "order-service.ts",
        .data = "import { UserRepository } from \"./user-repository\";\n" ++
            "class OrderService {\n" ++
            "  constructor(private repo: UserRepository) {}\n" ++
            "  create() {\n" ++
            "    this.repo.find(1);\n" ++
            "  }\n" ++
            "}\n",
    });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const rules = [_]lint.project_rule.ProjectRule{.{
        .id = "repository-isolation",
        .kind = .{ .restricted_callers = .{
            .callee_suffix = "Repository",
            .caller_suffix = "Repository",
        } },
    }};
    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root, .project_rules = &rules }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "order-service.ts:5:5 [repository-isolation] call to UserRepository.find is restricted to *Repository callers") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 2 files, 1 violations, 0 warnings") != null);
}

test "check: json diagnostics carry fingerprints for file and project rules" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    const source = "import { Db } from \"./infra/db\";\nconst value = source as any;\n";
    try project.tmp.dir.writeFile(io, .{ .sub_path = "app.ts", .data = source });
    try project.tmp.dir.createDirPath(io, "infra");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "infra/db.ts", .data = "export const Db = 1;\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const rules = [_]lint.project_rule.ProjectRule{.{
        .id = "no-infra",
        .kind = .{ .import_boundary = .{
            .from = "**/app.ts",
            .deny = "**/infra/**",
        } },
    }};
    var reporter: reports.Reporter = .{ .json = reports.Json.init(&out.writer) };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root, .project_rules = &rules }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);

    const JsonReport = struct {
        files: []const struct {
            path: []const u8,
            diagnostics: []const struct {
                rule_id: []const u8,
                range: lint.diagnostic.Range,
                fingerprint: []const u8,
            },
        },
    };
    const parsed = try std.json.parseFromSlice(JsonReport, gpa, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    var diagnostic_count: usize = 0;
    for (parsed.value.files) |file| {
        for (file.diagnostics) |d| {
            var expected = [_]lint.diagnostic.Diagnostic{.{
                .rule_id = d.rule_id,
                .language = "ts",
                .message = "message",
                .range = d.range,
            }};
            try lint.fingerprint.assign(gpa, file.path, source, &expected);
            defer gpa.free(expected[0].fingerprint);

            try std.testing.expectEqualStrings(expected[0].fingerprint, d.fingerprint);
            diagnostic_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), diagnostic_count);
}

test "check: setting severity warn demotes project violations and exits clean" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.initWithSettings(
        gpa,
        &.{.ts},
        "no-as-any",
        test_fixture.no_as_any_rule,
        &.{.{ .lang = null, .id = "domain-no-infra", .project = true, .severity = .warn }},
    );
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "domain");
    try project.tmp.dir.createDirPath(io, "infra");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "domain/user.ts", .data = "import { Db } from \"../infra/db\";\nexport class User {}\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "infra/db.ts", .data = "export const Db = 1;\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const rules = [_]lint.project_rule.ProjectRule{.{
        .id = "domain-no-infra",
        .kind = .{ .import_boundary = .{
            .from = "**/domain/**",
            .deny = "**/infra/**",
        } },
    }};
    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root, .project_rules = &rules }, &reporter);

    try std.testing.expectEqual(Exit.clean, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "domain/user.ts:1:21 warn [domain-no-infra] import \"../infra/db\" is denied from **/domain/**") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 2 files, 0 violations, 1 warnings") != null);
}

test "check: import-boundary project rules report violations" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "domain");
    try project.tmp.dir.createDirPath(io, "infra");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "domain/user.ts", .data = "import { Db } from \"../infra/db\";\nexport class User {}\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "infra/db.ts", .data = "export const Db = 1;\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const rules = [_]lint.project_rule.ProjectRule{.{
        .id = "domain-no-infra",
        .kind = .{ .import_boundary = .{
            .from = "**/domain/**",
            .deny = "**/infra/**",
        } },
    }};
    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root, .project_rules = &rules }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "domain/user.ts:1:21 [domain-no-infra] import \"../infra/db\" is denied from **/domain/**") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 2 files, 1 violations, 0 warnings") != null);
}

test "check: project kata rules report at the yaml rule positions" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const fact_repository_isolation = [_]lint.fact_rule.CompiledFactRule{.{
        .id = "repository-isolation",
        .fact = .call,
        .predicates = &.{
            .{ .scalar = .{ .op = .ends_with, .args = &.{ .{ .helper = .{ .id = .receiver_type, .capture = 0 } }, .{ .literal = "Repository" } } } },
            .{ .scalar = .{ .op = .not_ends_with, .args = &.{ .{ .field = .{ .capture = 0, .field = .container } }, .{ .literal = "Repository" } } } },
        },
        .message = &.{.{ .literal = "repositories can only be called by repositories" }},
    }};

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.writeFile(io, .{ .sub_path = "user-repository.ts", .data = "export class UserRepository {\n  find(id: number) {}\n}\n" });
    try project.tmp.dir.writeFile(io, .{
        .sub_path = "order-service.ts",
        .data = "import { UserRepository } from \"./user-repository\";\n" ++
            "class OrderService {\n" ++
            "  constructor(private repo: UserRepository) {}\n" ++
            "  create() {\n" ++
            "    this.repo.find(1);\n" ++
            "  }\n" ++
            "}\n",
    });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    fixture.engine.compiled_fact = &fact_repository_isolation;
    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "order-service.ts:5:5 [repository-isolation] repositories can only be called by repositories") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 2 files, 1 violations, 0 warnings") != null);
}

test "check: kata import rules report at the yaml rule positions" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "domain");
    try project.tmp.dir.createDirPath(io, "infra");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "domain/user.ts", .data = "import { Db } from \"../infra/db\";\nexport class User {}\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "infra/db.ts", .data = "export const Db = 1;\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const fact_rules = [_]lint.fact_rule.CompiledFactRule{.{
        .id = "domain-no-infra",
        .fact = .import,
        .predicates = &.{
            .{ .scalar = .{ .op = .glob, .args = &.{ .{ .field = .{ .capture = 0, .field = .path } }, .{ .literal = "**/domain/**" } } } },
            .{ .scalar = .{ .op = .glob, .args = &.{ .{ .helper = .{ .id = .resolved_import_source, .capture = 0 } }, .{ .literal = "**/infra/**" } } } },
        },
        .message = &.{.{ .literal = "infra imports are denied from the domain layer" }},
    }};
    fixture.engine.compiled_fact = &fact_rules;
    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "domain/user.ts:1:21 [domain-no-infra] infra imports are denied from the domain layer") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "checked 2 files, 1 violations, 0 warnings") != null);
}

test "check: --fix applies safe fixes and reports clean" {
    const runFix = @import("../tests/cli/analysis.zig").runFix;

    const parseint_fix_rule = @embedFile("../tests/cli/rules/safe-parseint.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const r = try runFix(gpa, io, parseint_fix_rule, &.{}, .safe);
    defer r.deinit(gpa);

    try std.testing.expectEqual(Exit.clean, r.outcome);
    try std.testing.expectEqualStrings("const n = Number.parseInt(\"5\", 10);\n", r.contents);
    try std.testing.expect(std.mem.indexOf(u8, r.report, "checked 1 files, 0 violations, 0 warnings") != null);
    try std.testing.expectEqualStrings("", r.errors);
}

test "check: --fix leaves unsafe fixes and the file untouched" {
    const runFix = @import("../tests/cli/analysis.zig").runFix;

    const parseint_unsafe_fix_rule = @embedFile("../tests/cli/rules/unsafe-parseint.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const r = try runFix(gpa, io, parseint_unsafe_fix_rule, &.{}, .safe);
    defer r.deinit(gpa);

    try std.testing.expectEqual(Exit.violations, r.outcome);
    try std.testing.expectEqualStrings("const n = parseInt(\"5\", 10);\n", r.contents);
}

test "check: --fix-unsafe applies unsafe fixes" {
    const runFix = @import("../tests/cli/analysis.zig").runFix;

    const parseint_unsafe_fix_rule = @embedFile("../tests/cli/rules/unsafe-parseint.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const r = try runFix(gpa, io, parseint_unsafe_fix_rule, &.{}, .unsafe);
    defer r.deinit(gpa);

    try std.testing.expectEqual(Exit.clean, r.outcome);
    try std.testing.expectEqualStrings("const n = Number.parseInt(\"5\", 10);\n", r.contents);
}

test "check: fix never override blocks application" {
    const runFix = @import("../tests/cli/analysis.zig").runFix;

    const parseint_fix_rule = @embedFile("../tests/cli/rules/safe-parseint.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const settings = [_]lint.rule.RuleSetting{.{ .lang = .ts, .id = "prefer-number-parseint", .fix = .never }};
    const r = try runFix(gpa, io, parseint_fix_rule, &settings, .safe);
    defer r.deinit(gpa);

    try std.testing.expectEqual(Exit.violations, r.outcome);
    try std.testing.expectEqualStrings("const n = parseInt(\"5\", 10);\n", r.contents);
}

test "check: fix unsafe-ok override applies an unsafe fix under --fix" {
    const runFix = @import("../tests/cli/analysis.zig").runFix;

    const parseint_unsafe_fix_rule = @embedFile("../tests/cli/rules/unsafe-parseint.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const settings = [_]lint.rule.RuleSetting{.{ .lang = .ts, .id = "prefer-number-parseint", .fix = .unsafe_ok }};
    const r = try runFix(gpa, io, parseint_unsafe_fix_rule, &settings, .safe);
    defer r.deinit(gpa);

    try std.testing.expectEqual(Exit.clean, r.outcome);
    try std.testing.expectEqualStrings("const n = Number.parseInt(\"5\", 10);\n", r.contents);
}

test "check: a fix that breaks parsing rolls back and reports the defect" {
    const runFix = @import("../tests/cli/analysis.zig").runFix;

    const parseint_broken_fix_rule =
        \\rule prefer-number-parseint {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where { text(@fn) == "parseInt" }
        \\  emit @match {
        \\    message "Prefer Number.parseInt"
        \\    fix safe @fn ")("
        \\  }
        \\}
    ;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const r = try runFix(gpa, io, parseint_broken_fix_rule, &.{}, .safe);
    defer r.deinit(gpa);

    try std.testing.expectEqual(Exit.violations, r.outcome);
    try std.testing.expectEqualStrings("const n = parseInt(\"5\", 10);\n", r.contents);
    try std.testing.expect(std.mem.indexOf(u8, r.errors, "fix for [prefer-number-parseint] introduces a syntax error") != null);
}

test "check: a flooding rule renders three findings plus a capped summary and still fails" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const a = v as any;\n" ++
        "const b = v as any;\n" ++
        "const c = v as any;\n" ++
        "const d = v as any;\n" ++
        "const e = v as any;\n" });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var reporter: reports.Reporter = .{ .json = reports.Json.init(&out.writer) };
    const outcome = try run(io, gpa, &fixture.engine, .{ .target = project.root, .max_matches = 1 }, &reporter);

    try std.testing.expectEqual(Exit.violations, outcome);
    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "\"capped\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "rule no-as-any fired 5 times in this file; showing 3, suppressed 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"violations\":5") != null);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, written, "\"rule_id\":\"no-as-any\""));
}

test "check: cached clean files still contribute to YAML and uncompiled kata project rules" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const recordCleanVerdict = @import("../tests/cli/analysis.zig").recordCleanVerdict;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const never_matches_rule = @embedFile("../tests/cli/rules/no-debugger.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.createDirPath(io, "domain");
    try project.tmp.dir.createDirPath(io, "infra");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "domain/user.ts", .data = "import { Db } from \"../infra/db\";\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "infra/db.ts", .data = "export const Db = 1;\n" });
    const cache: fs.clean_file_cache.Handle = .{ .dir = try project.path("cache"), .rules_hash = @splat(7) };
    try recordCleanVerdict(gpa, io, project.root, cache);

    const yaml_rules = [_]lint.project_rule.ProjectRule{.{
        .id = "domain-no-infra",
        .kind = .{ .import_boundary = .{ .from = "**/domain/**", .deny = "**/infra/**" } },
    }};
    const kata_rule =
        \\rule domain-no-infra {
        \\  kind project
        \\  match import @import
        \\  where {
        \\    glob(field(@import, path), "**/domain/**")
        \\    glob(resolvedImportSource(@import), "**/infra/**")
        \\  }
        \\  emit @import { message "infra imports are denied" }
        \\}
    ;
    for ([_]bool{ false, true }) |use_kata| {
        const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-debugger", never_matches_rule);
        defer fixture.deinit();
        if (use_kata) try fixture.rule_set.upsertProject(.{ .id = "domain-no-infra", .source = kata_rule }, .project);
        const rules: []const lint.project_rule.ProjectRule = if (use_kata) &.{} else &yaml_rules;

        const cached = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache, .project_rules = rules });
        defer gpa.free(cached.json);
        const fresh = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .project_rules = rules });
        defer gpa.free(fresh.json);

        try std.testing.expectEqual(Exit.violations, cached.outcome);
        try std.testing.expectEqual(Exit.violations, fresh.outcome);
        try std.testing.expectEqualStrings(fresh.json, cached.json);
    }
}

test "check: a cached clean file reports identically on the second run" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "clean.ts", .data = "const ok: string = \"y\";\n" });

    const cache: fs.clean_file_cache.Handle = .{ .dir = try project.path("cache"), .rules_hash = @splat(7) };

    const cold = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(cold.json);
    const warm = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(warm.json);

    try std.testing.expectEqual(Exit.clean, cold.outcome);
    try std.testing.expectEqual(Exit.clean, warm.outcome);
    try std.testing.expectEqualStrings(cold.json, warm.json);
}

test "check: a violating file is re-linted every run" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "bad.ts", .data = "const x = v as any;\n" });

    const cache: fs.clean_file_cache.Handle = .{ .dir = try project.path("cache"), .rules_hash = @splat(7) };

    const cold = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(cold.json);
    const warm = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(warm.json);

    try std.testing.expectEqual(Exit.violations, cold.outcome);
    try std.testing.expectEqual(Exit.violations, warm.outcome);
    try std.testing.expectEqualStrings(cold.json, warm.json);
    try std.testing.expect(std.mem.indexOf(u8, warm.json, "as any is not allowed") != null);
}

test "check: edited content after a clean run is linted again" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const ok: string = \"y\";\n" });

    const cache: fs.clean_file_cache.Handle = .{ .dir = try project.path("cache"), .rules_hash = @splat(7) };

    const clean = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(clean.json);

    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = v as any;\n" });

    const dirty = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(dirty.json);

    try std.testing.expectEqual(Exit.clean, clean.outcome);
    try std.testing.expectEqual(Exit.violations, dirty.outcome);
    try std.testing.expect(std.mem.indexOf(u8, dirty.json, "as any is not allowed") != null);
}

test "check: a different rules hash ignores cached clean verdicts" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const recordCleanVerdict = @import("../tests/cli/analysis.zig").recordCleanVerdict;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = v as any;\n" });

    const cache: fs.clean_file_cache.Handle = .{ .dir = try project.path("cache"), .rules_hash = @splat(7) };

    try recordCleanVerdict(gpa, io, project.root, cache);

    const stale = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(stale.json);

    var fresh_rules = cache;
    fresh_rules.rules_hash = @splat(9);
    const fresh = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = fresh_rules });
    defer gpa.free(fresh.json);

    try std.testing.expectEqual(Exit.clean, stale.outcome);
    try std.testing.expectEqual(Exit.violations, fresh.outcome);
}

test "check: fixing never consults the cache" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const recordCleanVerdict = @import("../tests/cli/analysis.zig").recordCleanVerdict;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = v as any;\n" });

    const cache: fs.clean_file_cache.Handle = .{ .dir = try project.path("cache"), .rules_hash = @splat(7) };

    try recordCleanVerdict(gpa, io, project.root, cache);

    const cached = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root, .cache = cache });
    defer gpa.free(cached.json);

    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const fixed = try jsonRun(gpa, io, &fixture.engine, .{
        .target = project.root,
        .cache = cache,
        .fixing = .{ .policy = .safe, .stderr = &err.writer },
    });
    defer gpa.free(fixed.json);

    try std.testing.expectEqual(Exit.clean, cached.outcome);
    try std.testing.expectEqual(Exit.violations, fixed.outcome);
}

test "check: a rule over the per-rule output limit truncates and reports the overflow" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const per_rule_output_limit = @import("per_rule_output_limit.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.initWithSettings(
        gpa,
        &.{.ts},
        "no-as-any",
        test_fixture.no_as_any_rule,
        &.{.{ .lang = .ts, .id = "no-as-any", .max_matches = 0 }},
    );
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (0..120) |i| try body.print(gpa, "const v{d} = x as any;\n", .{i});

    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = body.items });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "b.ts", .data = body.items });

    const r = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root });
    defer gpa.free(r.json);

    try std.testing.expectEqual(Exit.violations, r.outcome);
    try std.testing.expectEqual(
        @as(usize, per_rule_output_limit.per_rule),
        std.mem.count(u8, r.json, "as any is not allowed"),
    );
    try std.testing.expect(std.mem.indexOf(u8, r.json, "\"violations\":240") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        r.json,
        "\"capped_rules\":[{\"rule_id\":\"no-as-any\",\"suppressed\":40,\"files\":1}]",
    ) != null);
}

test "check: a rule under the per-rule output limit reports no overflow" {
    const test_fixture = @import("../test_fixture.zig");
    const jsonRun = @import("../tests/cli/analysis.zig").jsonRun;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", test_fixture.no_as_any_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = v as any;\n" });

    const r = try jsonRun(gpa, io, &fixture.engine, .{ .target = project.root });
    defer gpa.free(r.json);

    try std.testing.expect(std.mem.indexOf(u8, r.json, "\"capped_rules\":[]") != null);
}

test "check: the text report lists per-rule overflow before the summary" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try test_fixture.Fixture.initWithSettings(
        gpa,
        &.{.ts},
        "no-as-any",
        test_fixture.no_as_any_rule,
        &.{.{ .lang = .ts, .id = "no-as-any", .max_matches = 0 }},
    );
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (0..210) |i| try body.print(gpa, "const v{d} = x as any;\n", .{i});
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = body.items });

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var reporter: reports.Reporter = .{ .text = .{ .writer = &out.writer } };
    _ = try run(io, gpa, &fixture.engine, .{ .target = project.root }, &reporter);

    const written = out.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "rule no-as-any: and 10 more in 1 files\nchecked 1 files, 210 violations, 0 warnings\n") != null);
}
