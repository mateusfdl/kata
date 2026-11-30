const std = @import("std");

const fs = @import("../fs.zig");
const lint = @import("engine");
const context_cache = @import("context_cache.zig");
const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
const Policy = @import("../sources.zig").context.Policy;

const diagnostic = lint.diagnostic;
const language = lint.language;
const Engine = lint.Engine;

pub const Input = struct {
    language: language.Name,
    source: []const u8,
    filename: ?[]const u8 = null,
};

pub const Error = error{
    FixtureCheckFailed,
    ProjectContextFailed,
    ProjectConfigurationFailed,
    LintFailed,
    FingerprintFailed,
    DiskBaselineComparisonFailed,
    ProjectAnalysisFailed,
    CapsFailed,
};

pub fn failureMessage(err: Error) []const u8 {
    return switch (err) {
        error.FixtureCheckFailed => "fixture check failed",
        error.ProjectContextFailed => "project context failed",
        error.ProjectConfigurationFailed => "project configuration failed",
        error.LintFailed => "lint failed",
        error.FingerprintFailed => "fingerprint failed",
        error.DiskBaselineComparisonFailed => "failed to compare diagnostics with the file on disk",
        error.ProjectAnalysisFailed => "project analysis failed",
        error.CapsFailed => "caps failed",
    };
}

pub const Context = struct {
    policy: Policy,
    io: std.Io,
    project: ?*lint.Project = null,
    cache: ?*context_cache.Cache = null,
    diagnostics_cache: ?*file_diagnostics_cache.FileDiagnosticsCache = null,
    cache_dir: ?[]const u8 = null,

    fn select(self: Context, arena: std.mem.Allocator, filename: ?[]const u8) Error!Selection {
        if (self.cache) |cache| {
            // An index uses its root's policy for every file, including files
            // beneath a nested .kata directory. File-only requests select by path.
            const start_path = if (self.project != null) self.policy.root else filename;
            const entry = cache.acquire(arena, start_path) catch return error.ProjectContextFailed;
            if (entry) |p| return .{ .policy = p.ctx.policy(), .diagnostics_cache = &p.diagnostics_cache };
        }
        return .{ .policy = self.policy, .diagnostics_cache = self.diagnostics_cache };
    }
};

const Selection = struct {
    policy: Policy,
    diagnostics_cache: ?*file_diagnostics_cache.FileDiagnosticsCache,
};

pub fn run(
    ctx: Context,
    arena: std.mem.Allocator,
    input: Input,
) Error!diagnostic.Report {
    const lang = input.language;
    const source = input.source;

    if (input.filename) |filename| {
        const is_fixture = fs.rules.isFixturePath(ctx.io, filename) catch
            return error.FixtureCheckFailed;
        if (is_fixture)
            return .{
                .language = lang.toString(),
                .diagnostics = &.{},
                .clean = true,
            };
    }

    const selected = try ctx.select(arena, input.filename);
    const engine = selected.policy.engine;
    const policy = selected.policy.resolved;

    const disk_cache: ?fs.clean_file_cache.Entry = handle: {
        if (!policy.cache) break :handle null;
        if (ctx.project != null) break :handle null;
        const dir = ctx.cache_dir orelse break :handle null;
        const path = input.filename orelse break :handle null;
        const cache: fs.clean_file_cache.Handle = .{ .dir = dir, .rules_hash = selected.policy.rules_hash };
        break :handle cache.entry(.{ .language = lang, .source = source, .path = path });
    };

    if (ctx.project) |project| {
        project.configure(engine, policy.project_rules) catch return error.ProjectConfigurationFailed;
    }

    const cache_generation: u64 = if (ctx.project) |p|
        (if (p.hasCrossFileRules()) p.indexGeneration() else 0)
    else
        0;

    var content_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &content_hash, .{});

    const diagnostics = lookup: {
        if (selected.diagnostics_cache) |cache| {
            if (input.filename) |path| {
                // A generation-matched hit proves the index has not changed
                // since the entry was stored, so the file's facts are already
                // indexed for this exact content and re-indexing is redundant.
                if (cache.get(path, lang, content_hash, cache_generation)) |cached| {
                    break :lookup arena.dupe(diagnostic.Diagnostic, cached) catch
                        return error.LintFailed;
                }
            }
        }

        if (disk_cache) |cache| {
            if (cache.isClean(ctx.io))
                break :lookup arena.alloc(diagnostic.Diagnostic, 0) catch
                    return error.LintFailed;
        }

        const fresh = if (ctx.project) |project| lint: {
            const path = input.filename orelse break :lint engine.lint(arena, source, lang, null) catch
                return error.LintFailed;
            break :lint project.lint(arena, source, lang, path) catch
                return error.LintFailed;
        } else engine.lint(arena, source, lang, input.filename) catch
            return error.LintFailed;

        lint.fingerprint.assign(arena, input.filename orelse "", source, fresh) catch
            return error.FingerprintFailed;

        if (selected.diagnostics_cache) |cache| {
            // Caching is an optimization. Allocation failure must not turn a
            // successful lint into a failed request.
            const post_lint_generation: u64 = if (ctx.project) |p|
                (if (p.hasCrossFileRules()) p.indexGeneration() else 0)
            else
                0;
            if (input.filename) |path| cache.put(path, lang, content_hash, post_lint_generation, fresh) catch {};
        }

        if (disk_cache) |cache| {
            if (fresh.len == 0) cache.markClean(ctx.io);
        }

        break :lookup fresh;
    };

    demoteErrorsMatchingDisk(ctx, engine, policy.warn_on_existing_errors, arena, lang, input.filename, source, diagnostics) catch
        return error.DiskBaselineComparisonFailed;

    const all = appendProjectDiagnostics(ctx, arena, input.filename, diagnostics) catch
        return error.ProjectAnalysisFailed;

    lint.fingerprint.assign(arena, input.filename orelse "", source, all) catch
        return error.FingerprintFailed;

    const rendered = lint.caps.apply(arena, all, engine.settings, policy.max_matches_per_file) catch
        return error.CapsFailed;

    return .{
        .language = lang.toString(),
        .diagnostics = rendered,
        .clean = !diagnostic.hasErrors(all),
    };
}

fn demoteErrorsMatchingDisk(
    ctx: Context,
    engine: *Engine,
    warn_on_existing_errors: bool,
    arena: std.mem.Allocator,
    lang: language.Name,
    filename: ?[]const u8,
    source: []const u8,
    diagnostics: []diagnostic.Diagnostic,
) !void {
    if (!warn_on_existing_errors) return;

    const io = ctx.io;
    const path = filename orelse return;

    if (!diagnostic.hasErrors(diagnostics)) return;

    const baseline_source = fs.source.read(io, arena, path) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return,
        else => return err,
    };

    const before = try engine.lint(arena, baseline_source, lang, path);
    try lint.fingerprint.assign(arena, path, baseline_source, before);
    _ = try lint.baseline.demote(arena, source, diagnostics, baseline_source, before);
}

fn appendProjectDiagnostics(
    ctx: Context,
    arena: std.mem.Allocator,
    filename: ?[]const u8,
    diagnostics: []diagnostic.Diagnostic,
) ![]diagnostic.Diagnostic {
    const project = ctx.project orelse return diagnostics;
    const path = filename orelse return diagnostics;

    const violations = try project.diagnostics(arena, path);
    var out: std.ArrayList(diagnostic.Diagnostic) = .empty;
    try out.appendSlice(arena, diagnostics);

    for (violations) |v| try out.append(arena, v.diagnostic);

    std.mem.sort(diagnostic.Diagnostic, out.items, {}, diagnostic.lessThan);

    return out.toOwnedSlice(arena);
}

test "linting: rule fixtures are skipped" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.createDirPath(io, "ts+tsx/tests");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "ts+tsx/no-as-any.kata", .data = "rule no-as-any {}\n" });

    const filename = try project.path("ts+tsx/tests/no-as-any.ts");

    const report = try run(fixtures.context(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = "const x = (foo[0] as any).bar;",
    });

    try std.testing.expectEqualStrings("ts", report.language);
    try std.testing.expect(report.clean);
    try std.testing.expectEqual(@as(usize, 0), report.diagnostics.len);
}

test "linting: project rules report violations for the linted file only" {
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var index = try fixtures.repositoryProject(gpa, &fixture.engine);
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");
    try index.replace(order_service_src, .ts, "/proj/other-service.ts");

    const ctx = fixtures.indexedContext(&index);

    const report = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/order-service.ts",
        .source = order_service_src,
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqualStrings("repository-isolation", report.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings(
        "call to UserRepository.find is restricted to *Repository callers",
        report.diagnostics[0].message,
    );
    try std.testing.expectEqual(@as(u32, 4), report.diagnostics[0].range.start.line);
}

test "linting: project violations demoted by warnings leave the report clean" {
    const test_fixture = @import("../test_fixture.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try test_fixture.Fixture.initWithSettings(gpa, &.{ .ts, .tsx }, "no-as-any", test_fixture.no_as_any_rule, &.{.{ .lang = null, .id = "repository-isolation", .project = true, .severity = .warn }});
    defer fixture.deinit();

    var index = try fixtures.repositoryProject(gpa, &fixture.engine);
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");
    try index.replace(order_service_src, .ts, "/proj/other-service.ts");

    const ctx = fixtures.indexedContext(&index);

    const report = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/order-service.ts",
        .source = order_service_src,
    });

    try std.testing.expect(report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, report.diagnostics[0].severity);
}

test "linting: lint requests update the project index incrementally" {
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");
    const fixed_order_service_src =
        "class OrderService {\n" ++
        "  create() {}\n" ++
        "}\n";

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var index = try fixtures.repositoryProject(gpa, &fixture.engine);
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");

    const ctx = fixtures.indexedContext(&index);

    const first = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/order-service.ts",
        .source = order_service_src,
    });
    try std.testing.expectEqual(@as(usize, 1), first.diagnostics.len);

    const second = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/order-service.ts",
        .source = fixed_order_service_src,
    });
    try std.testing.expect(second.clean);
    try std.testing.expectEqual(@as(usize, 0), second.diagnostics.len);
}

test "linting: requests without a filename skip project analysis" {
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var index = try fixtures.repositoryProject(gpa, &fixture.engine);
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");

    const ctx = fixtures.indexedContext(&index);

    const report = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .source = order_service_src,
    });

    try std.testing.expect(report.clean);
}

test "linting: warn-only diagnostics keep the report clean" {
    const test_fixture = @import("../test_fixture.zig");
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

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

    const report = try run(fixtures.context(fixture), arena.allocator(), .{
        .language = .ts,
        .source = "const x = (foo[0] as any).bar;",
    });

    try std.testing.expect(report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, report.diagnostics[0].severity);
}

test "linting: an error matching the file on disk becomes a warning" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const disk_source_with_error = "const a = x as any;\n";
    const source_with_moved_error = "const clean: string = \"ok\";\nconst a = x as any;\n";

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = disk_source_with_error });

    const filename = try project.path("a.ts");

    const report = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = source_with_moved_error,
    });

    try std.testing.expect(report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, report.diagnostics[0].severity);
    try std.testing.expectEqual(true, report.diagnostics[0].demoted);
}

test "linting: a replacement error remains an error" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const disk_source_with_error = "const a = x as any;\n";
    const source_with_replacement_error = "const b = y as any;\n";

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = disk_source_with_error });

    const filename = try project.path("a.ts");

    const report = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = source_with_replacement_error,
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.@"error", report.diagnostics[0].severity);
    try std.testing.expectEqual(false, report.diagnostics[0].demoted);
}

test "linting: an additional error remains an error" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const disk_source_with_error = "const a = x as any;\n";
    const source_with_added_error = "const a = x as any;\nconst b = y as any;\n";

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = disk_source_with_error });

    const filename = try project.path("a.ts");

    const report = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = source_with_added_error,
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 2), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, report.diagnostics[0].severity);
    try std.testing.expectEqual(true, report.diagnostics[0].demoted);
    try std.testing.expectEqual(diagnostic.Severity.@"error", report.diagnostics[1].severity);
    try std.testing.expectEqual(false, report.diagnostics[1].demoted);
}

test "linting: a missing file has no existing errors" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const disk_source_with_error = "const a = x as any;\n";

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    const filename = try project.path("new.ts");

    const report = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = disk_source_with_error,
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.@"error", report.diagnostics[0].severity);
}

test "linting: existing errors come from the current file on disk" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const disk_source_with_error = "const a = x as any;\n";
    const source_with_moved_error = "const clean: string = \"ok\";\nconst a = x as any;\n";

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = disk_source_with_error });

    const filename = try project.path("a.ts");

    const first = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = source_with_moved_error,
    });
    try std.testing.expect(first.clean);

    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const clean: string = \"ok\";\n" });

    const second = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = source_with_moved_error,
    });
    try std.testing.expect(!second.clean);
    try std.testing.expectEqual(diagnostic.Severity.@"error", second.diagnostics[0].severity);
}

test "linting: existing warnings do not mask new errors" {
    const test_fixture = @import("../test_fixture.zig");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const mixed_rule =
        \\rule no-as-any {
        \\  lang ts
        \\  match as_expression @match {
        \\    child: predefined_type @t
        \\  }
        \\  where { text(@t) == "any" }
        \\  emit @match { message "as any is not allowed" }
        \\}
        \\rule no-as-any {
        \\  lang ts
        \\  severity warn
        \\  match non_null_expression @match
        \\  emit @match { message "no non-null assertions" }
        \\}
    ;
    const fixture = try test_fixture.Fixture.init(gpa, &.{.ts}, "no-as-any", mixed_rule);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const a = x as any;\nconst b = y!;\n" });

    const filename = try project.path("a.ts");

    const report = try run(fixtures.contextWarningOnExistingErrors(fixture), arena.allocator(), .{
        .language = .ts,
        .filename = filename,
        .source = "const a = x as any;\nconst c = z as any;\n",
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 2), report.diagnostics.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, report.diagnostics[0].severity);
    try std.testing.expectEqual(true, report.diagnostics[0].demoted);
    try std.testing.expectEqual(diagnostic.Severity.@"error", report.diagnostics[1].severity);
    try std.testing.expectEqual(false, report.diagnostics[1].demoted);
}

test "linting: diagnostics keep their severity without a filename" {
    const fixtures = @import("../tests/server/utils.zig");

    const disk_source_with_error = "const a = x as any;\n";

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var ctx = fixtures.context(fixture);
    ctx.policy.resolved.warn_on_existing_errors = true;

    const report = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .source = disk_source_with_error,
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(diagnostic.Severity.@"error", report.diagnostics[0].severity);
}

test "linting: project kata rules flag a write" {
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");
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
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    fixture.engine.compiled_fact = &fact_repository_isolation;
    var index = try lint.Project.init(gpa, &fixture.engine, &.{});
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");

    const ctx = fixtures.indexedContext(&index);

    const report = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/order-service.ts",
        .source = order_service_src,
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqualStrings("repository-isolation", report.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings(
        "repositories can only be called by repositories",
        report.diagnostics[0].message,
    );
    try std.testing.expectEqual(@as(u32, 4), report.diagnostics[0].range.start.line);
}

test "linting: the diagnostics cache invalidates cross-file diagnostics after another file changes" {
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    try fixtures.addResolvedCallRule(fixture);

    var index = try lint.Project.init(gpa, &fixture.engine, &.{});
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.indexedContext(&index);
    ctx.diagnostics_cache = &cache;

    const request: Input = .{
        .language = .ts,
        .filename = "/proj/run.ts",
        .source = "function run(repo: UserRepository) { repo.find(1); }\n",
    };
    const first = try run(ctx, arena.allocator(), request);
    try index.replace("export const missing = 1;\n", .ts, "/proj/user-repository.ts");
    const second = try run(ctx, arena.allocator(), request);

    try std.testing.expectEqual(@as(usize, 1), first.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), second.diagnostics.len);
}

test "linting: the diagnostics cache re-lints when content changes" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.context(fixture);
    ctx.diagnostics_cache = &cache;

    const first = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/a.ts",
        .source = "const x = (foo[0] as any).bar;",
    });
    const second = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .filename = "/proj/a.ts",
        .source = "const x = (foo[0] as any).bar;\nconst y = (foo[1] as any).bar;",
    });

    try std.testing.expectEqual(@as(usize, 1), first.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 2), second.diagnostics.len);
}

test "linting: the diagnostics cache keeps explicit languages separate for one path" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.context(fixture);
    ctx.diagnostics_cache = &cache;

    const source = "const x = (foo[0] as any).bar;";
    const typescript = try run(ctx, arena.allocator(), .{
        .filename = "/proj/input",
        .language = .ts,
        .source = source,
    });
    const go = try run(ctx, arena.allocator(), .{
        .filename = "/proj/input",
        .language = .go,
        .source = source,
    });

    try std.testing.expectEqual(@as(usize, 1), typescript.diagnostics.len);
    try std.testing.expectEqualStrings("ts", typescript.language);
    try std.testing.expectEqual(@as(usize, 0), go.diagnostics.len);
    try std.testing.expectEqualStrings("go", go.language);
}

test "linting: the diagnostics cache restores the facts for the cached source" {
    const fixtures = @import("../tests/server/utils.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");
    const fixed_order_service_src =
        "class OrderService {\n" ++
        "  create() {}\n" ++
        "}\n";

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var index = try fixtures.repositoryProject(gpa, &fixture.engine);
    defer index.deinit();
    try index.replace(user_repository_src, .ts, "/proj/user-repository.ts");

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.indexedContext(&index);
    ctx.diagnostics_cache = &cache;

    const violating: Input = .{
        .language = .ts,
        .filename = "/proj/order-service.ts",
        .source = order_service_src,
    };
    const first = try run(ctx, arena.allocator(), violating);
    try index.replace(fixed_order_service_src, .ts, "/proj/order-service.ts");
    const cached = try run(ctx, arena.allocator(), violating);

    try std.testing.expectEqual(@as(usize, 1), first.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), cached.diagnostics.len);
    try std.testing.expectEqualStrings("repository-isolation", cached.diagnostics[0].rule_id);
}

test "linting: a changed buffer misses the disk cache" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    var ctx = fixtures.context(fixture);
    ctx.cache_dir = try project.path("cache");
    ctx.policy.resolved.cache = true;

    const clean = try run(ctx, a, .{
        .language = .ts,
        .filename = "/proj/a.ts",
        .source = "const x: string = \"ok\";",
    });
    const dirty = try run(ctx, a, .{
        .language = .ts,
        .filename = "/proj/a.ts",
        .source = "const x = (foo[0] as any).bar;",
    });

    try std.testing.expect(clean.clean);
    try std.testing.expect(!dirty.clean);
    try std.testing.expectEqual(@as(usize, 1), dirty.diagnostics.len);
}

test "linting: a violating buffer is never marked clean" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    var ctx = fixtures.context(fixture);
    ctx.cache_dir = try project.path("cache");
    ctx.policy.resolved.cache = true;

    const source = "const x = (foo[0] as any).bar;";
    _ = try run(ctx, a, .{ .language = .ts, .filename = "/proj/a.ts", .source = source });

    const cache: fs.clean_file_cache.Handle = .{ .dir = ctx.cache_dir.?, .rules_hash = ctx.policy.rules_hash };

    try std.testing.expectEqual(false, cache.entry(.{ .language = .ts, .source = source, .path = "/proj/a.ts" }).isClean(io));
}

test "linting: the disk cache stays untouched when it is disabled" {
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    var ctx = fixtures.context(fixture);
    ctx.cache_dir = try project.path("cache");

    const source = "const x: string = \"ok\";";
    _ = try run(ctx, a, .{ .language = .ts, .filename = "/proj/a.ts", .source = source });

    const cache: fs.clean_file_cache.Handle = .{ .dir = ctx.cache_dir.?, .rules_hash = ctx.policy.rules_hash };

    try std.testing.expectEqual(false, cache.entry(.{ .language = .ts, .source = source, .path = "/proj/a.ts" }).isClean(io));
}

test "linting: a flooding rule is capped in the response but stays unclean" {
    const fixtures = @import("../tests/server/utils.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var ctx = fixtures.context(fixture);
    ctx.policy.resolved.max_matches_per_file = 1;

    const report = try run(ctx, arena.allocator(), .{
        .language = .ts,
        .source = "const a = v as any;\n" ++
            "const b = v as any;\n" ++
            "const c = v as any;\n" ++
            "const d = v as any;\n" ++
            "const e = v as any;\n",
    });

    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 4), report.diagnostics.len);
    try std.testing.expectEqual(false, report.diagnostics[0].capped);
    try std.testing.expectEqual(true, report.diagnostics[3].capped);
    try std.testing.expectEqualStrings(
        "rule no-as-any fired 5 times in this file; showing 3, suppressed 2; a flood usually means a broken pattern or wrong scope",
        report.diagnostics[3].message,
    );
}
