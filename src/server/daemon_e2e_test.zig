test "daemon: answers a client-encoded request over a unix socket" {
    const std = @import("std");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const fixtures = @import("../tests/server/utils.zig");
    const daemon = @import("daemon.zig");
    const protocol = @import("protocol.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    const project = try TmpProject.init();
    defer project.deinit();

    const socket_path = try project.path("kata-test.sock");

    const address = try std.Io.net.UnixAddress.init(socket_path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    const client_stream = try address.connect(io);
    defer client_stream.close(io);

    var client_write_buf: [4096]u8 = undefined;
    var client_writer = client_stream.writer(io, &client_write_buf);
    try protocol.encode(a, &client_writer.interface, protocol.Request{
        .language = "ts",
        .source = "const x = (foo[0] as any).bar;",
    });

    const served = try listener.accept(io);
    defer served.close(io);

    var server_read_buf: [4096]u8 = undefined;
    var server_write_buf: [4096]u8 = undefined;
    var server_reader = served.reader(io, &server_read_buf);
    var server_writer = served.writer(io, &server_write_buf);

    const stop = daemon.processConnection(gpa, fixtures.context(fixture), &server_reader.interface, &server_writer.interface);
    try std.testing.expect(!stop);

    var client_read_buf: [4096]u8 = undefined;
    var client_reader = client_stream.reader(io, &client_read_buf);
    const parsed = try protocol.decode(protocol.Response, a, &client_reader.interface);

    try std.testing.expectEqual(protocol.Status.ok, parsed.value.status);
    const report = parsed.value.report.?;
    try std.testing.expectEqualStrings("ts", report.language);
    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqualStrings("as any is not allowed", report.diagnostics[0].message);
}

test "daemon: an indexed project keeps its root policy for files in nested projects" {
    const std = @import("std");
    const lint = @import("engine");
    const LintSetup = @import("../cli/lint_setup.zig").LintSetup;
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

    const flag_zzz_kata_rule = @embedFile("../tests/server/flag-zzz.kata");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const harness = try fixtures.ProjectHarness.init();
    defer harness.deinit();
    try harness.project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try harness.project.tmp.dir.createDirPath(io, "proj/nested/.kata");
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    flag-zzz:\n" });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/flag-zzz.kata", .data = flag_zzz_kata_rule });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/nested/.kata/rules.yaml", .data = "rules:\n  ts:\n    no-as-any:\n" });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/nested/a.ts", .data = "const zzz = 1;\n" });

    var env = TestEnv.init("");
    defer env.deinit();
    var lint_setup = try LintSetup.load(env.env(), try harness.project.path("proj"));
    defer lint_setup.deinit();
    var index = try lint.Project.init(gpa, &lint_setup.ctx.engine, lint_setup.ctx.resolved.project_rules);
    defer index.deinit();
    var ctx = try lint_setup.lintContext(env.env());
    ctx.project = &index;
    ctx.cache = &harness.cache;

    const resp = (try sendRequest(ctx, env.arena.allocator(), .{
        .filename = try harness.project.path("proj/nested/a.ts"),
        .source = "const zzz = 1;\n",
    })).response;
    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    try std.testing.expectEqual(false, resp.report.?.clean);
    try std.testing.expectEqual(@as(usize, 1), resp.report.?.diagnostics.len);
    try std.testing.expectEqualStrings("flag-zzz", resp.report.?.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings("zzz is banned here", resp.report.?.diagnostics[0].message);
}

test "daemon: reloading an indexed root replaces its YAML project rules with its engine" {
    const std = @import("std");
    const lint = @import("engine");
    const LintSetup = @import("../cli/lint_setup.zig").LintSetup;
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

    const user_repository_src = @embedFile("../tests/server/user-repository.ts");
    const order_service_src = @embedFile("../tests/server/order-service.ts");
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const harness = try fixtures.ProjectHarness.init();
    defer harness.deinit();
    try harness.project.tmp.dir.createDirPath(io, "proj/.kata");
    const rule = "project-rules:\n  repository-isolation:\n    kind: restricted-callers\n    callee-suffix: Repository\n    caller-suffix: ";
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = rule ++ "Repository\n" });

    var env = TestEnv.init("");
    defer env.deinit();
    var lint_setup = try LintSetup.load(env.env(), try harness.project.path("proj"));
    defer lint_setup.deinit();
    var index = try lint.Project.init(gpa, &lint_setup.ctx.engine, lint_setup.ctx.resolved.project_rules);
    defer index.deinit();
    try index.replace(user_repository_src, .ts, try harness.project.path("proj/user-repository.ts"));
    var ctx = try lint_setup.lintContext(env.env());
    ctx.project = &index;
    ctx.cache = &harness.cache;
    const request: protocol.Request = .{
        .filename = try harness.project.path("proj/order-service.ts"),
        .source = order_service_src,
    };

    const before = (try sendRequest(ctx, env.arena.allocator(), request)).response;
    try std.testing.expectEqual(protocol.Status.ok, before.status);
    try std.testing.expectEqual(false, before.report.?.clean);
    try std.testing.expectEqual(@as(usize, 1), before.report.?.diagnostics.len);
    try std.testing.expectEqualStrings("repository-isolation", before.report.?.diagnostics[0].rule_id);

    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = rule ++ "Service\n" });
    const after = (try sendRequest(ctx, env.arena.allocator(), request)).response;
    try std.testing.expectEqual(protocol.Status.ok, after.status);
    try std.testing.expectEqual(true, after.report.?.clean);
    try std.testing.expectEqual(@as(usize, 0), after.report.?.diagnostics.len);
}

test "daemon: file outside any project falls back to the daemon engine" {
    const std = @import("std");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();
    const harness = try fixtures.ProjectHarness.init();
    defer harness.deinit();

    var ctx = fixtures.context(fixture);
    ctx.cache = &harness.cache;

    const resp = (try sendRequest(ctx, arena.allocator(), .{
        .filename = "/kata-daemon-test-absent/main.ts",
        .source = "const x = (foo[0] as any).bar;",
    })).response;

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    const report = resp.report.?;
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqualStrings("no-as-any", report.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings("as any is not allowed", report.diagnostics[0].message);
}

test "daemon: project settings can warn on existing errors while the daemon default keeps them as errors" {
    const std = @import("std");
    const lint = @import("engine");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

    const flag_zzz_kata_rule = @embedFile("../tests/server/flag-zzz.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();
    const harness = try fixtures.ProjectHarness.init();
    defer harness.deinit();

    try harness.project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "warn-on-existing-errors: true\nrules:\n  ts:\n    flag-zzz:\n" });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/flag-zzz.kata", .data = flag_zzz_kata_rule });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/a.ts", .data = "const zzz = 1;\n" });

    var ctx = fixtures.context(fixture);
    ctx.cache = &harness.cache;

    const resp = (try sendRequest(ctx, arena.allocator(), .{
        .filename = try harness.project.path("proj/a.ts"),
        .source = "const zzz = 2;\n",
    })).response;

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    const report = resp.report.?;
    try std.testing.expect(report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqual(lint.diagnostic.Severity.warn, report.diagnostics[0].severity);
}

test "daemon: broken project rules yaml fails the request" {
    const std = @import("std");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();
    const harness = try fixtures.ProjectHarness.init();
    defer harness.deinit();

    try harness.project.tmp.dir.createDirPath(io, "proj/.kata");
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "nonsense: true\n" });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/a.ts", .data = "const ok = 1;\n" });

    var ctx = fixtures.context(fixture);
    ctx.cache = &harness.cache;

    const resp = (try sendRequest(ctx, arena.allocator(), .{
        .filename = try harness.project.path("proj/a.ts"),
        .source = "const ok = 1;",
    })).response;

    try std.testing.expectEqual(protocol.Status.fail, resp.status);
    try std.testing.expectEqualStrings("project context failed", resp.message.?);
}

test "daemon: cached project context lints with kata project rules" {
    const std = @import("std");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

    const flag_zzz_kata_rule = @embedFile("../tests/server/flag-zzz.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();
    const harness = try fixtures.ProjectHarness.init();
    defer harness.deinit();

    try harness.project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    flag-zzz:\n" });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/flag-zzz.kata", .data = flag_zzz_kata_rule });
    try harness.project.tmp.dir.writeFile(io, .{ .sub_path = "proj/main.ts", .data = "const ok = 1;\n" });

    var ctx = fixtures.context(fixture);
    ctx.cache = &harness.cache;

    const resp = (try sendRequest(ctx, arena.allocator(), .{
        .filename = try harness.project.path("proj/main.ts"),
        .source = "const zzz = 1;",
    })).response;

    try std.testing.expectEqual(protocol.Status.ok, resp.status);
    const report = resp.report.?;
    try std.testing.expect(!report.clean);
    try std.testing.expectEqual(@as(usize, 1), report.diagnostics.len);
    try std.testing.expectEqualStrings("flag-zzz", report.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings("zzz is banned here", report.diagnostics[0].message);
}

test "daemon: fact queries keep cross-file candidates on a cache hit" {
    const std = @import("std");
    const lint = @import("engine");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
    const protocol = @import("protocol.zig");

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

    const request: protocol.Request = .{
        .filename = "/proj/run.ts",
        .source = "function run(repo: UserRepository) { repo.find(1); }\n",
    };
    const first = try sendRequest(ctx, arena.allocator(), request);
    const cached = try sendRequest(ctx, arena.allocator(), request);

    try std.testing.expectEqual(@as(usize, 1), first.response.report.?.diagnostics.len);
    try std.testing.expectEqualStrings("resolved-call", first.response.report.?.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings(first.bytes, cached.bytes);
}

test "daemon: repeated cross-file cache hits stay byte-identical" {
    const std = @import("std");
    const lint = @import("engine");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
    const protocol = @import("protocol.zig");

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

    const request: protocol.Request = .{
        .filename = "/proj/run.ts",
        .source = "function run(repo: UserRepository) { repo.find(1); }\n",
    };
    const first = try sendRequest(ctx, arena.allocator(), request);
    const second = try sendRequest(ctx, arena.allocator(), request);
    const third = try sendRequest(ctx, arena.allocator(), request);

    try std.testing.expectEqual(@as(usize, 1), first.response.report.?.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), second.response.report.?.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), third.response.report.?.diagnostics.len);
    try std.testing.expectEqualStrings(first.bytes, second.bytes);
    try std.testing.expectEqualStrings(first.bytes, third.bytes);
}

test "daemon: the diagnostics cache ignores unrelated index changes without cross-file rules" {
    const std = @import("std");
    const lint = @import("engine");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
    const protocol = @import("protocol.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var index = try lint.Project.init(gpa, &fixture.engine, &.{});
    defer index.deinit();

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.indexedContext(&index);
    ctx.diagnostics_cache = &cache;

    const request: protocol.Request = .{
        .filename = "/proj/a.ts",
        .source = "const x = (foo[0] as any).bar;",
    };
    const first = try sendRequest(ctx, arena.allocator(), request);
    try index.replace("const unrelated = 1;\n", .ts, "/proj/b.ts");
    const second = try sendRequest(ctx, arena.allocator(), request);

    try std.testing.expectEqual(@as(usize, 1), first.response.report.?.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), second.response.report.?.diagnostics.len);
    try std.testing.expectEqualStrings(first.bytes, second.bytes);
}

test "daemon: the diagnostics cache returns an identical response for unchanged content" {
    const std = @import("std");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
    const protocol = @import("protocol.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = try fixtures.newFixture(gpa);
    defer fixture.deinit();

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.context(fixture);
    ctx.diagnostics_cache = &cache;

    const request: protocol.Request = .{
        .filename = "/proj/a.ts",
        .source = "const x = (foo[0] as any).bar;",
    };

    const first = try sendRequest(ctx, arena.allocator(), request);
    const second = try sendRequest(ctx, arena.allocator(), request);

    try std.testing.expectEqual(protocol.Status.ok, second.response.status);
    try std.testing.expectEqual(@as(usize, 1), second.response.report.?.diagnostics.len);
    try std.testing.expectEqualStrings(first.bytes, second.bytes);
}

test "daemon: cached diagnostics are compared with the file on disk" {
    const std = @import("std");
    const lint = @import("engine");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
    const protocol = @import("protocol.zig");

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

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.contextWarningOnExistingErrors(fixture);
    ctx.diagnostics_cache = &cache;

    const request: protocol.Request = .{
        .filename = filename,
        .source = source_with_added_error,
    };

    const first = try sendRequest(ctx, arena.allocator(), request);
    const second = try sendRequest(ctx, arena.allocator(), request);

    try std.testing.expectEqual(lint.diagnostic.Severity.warn, first.response.report.?.diagnostics[0].severity);
    try std.testing.expectEqual(true, first.response.report.?.diagnostics[0].demoted);
    try std.testing.expectEqual(lint.diagnostic.Severity.warn, second.response.report.?.diagnostics[0].severity);
    try std.testing.expectEqual(true, second.response.report.?.diagnostics[0].demoted);
    try std.testing.expectEqualStrings(first.bytes, second.bytes);
}

test "daemon: project violations appear on a cache hit" {
    const std = @import("std");
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const file_diagnostics_cache = @import("file_diagnostics_cache.zig");
    const protocol = @import("protocol.zig");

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

    var cache = try file_diagnostics_cache.FileDiagnosticsCache.init(gpa, 16);
    defer cache.deinit();
    var ctx = fixtures.indexedContext(&index);
    ctx.diagnostics_cache = &cache;

    const request: protocol.Request = .{
        .filename = "/proj/order-service.ts",
        .source = order_service_src,
    };

    const first = try sendRequest(ctx, arena.allocator(), request);
    const second = try sendRequest(ctx, arena.allocator(), request);

    try std.testing.expectEqualStrings("repository-isolation", first.response.report.?.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings("repository-isolation", second.response.report.?.diagnostics[0].rule_id);
    try std.testing.expectEqualStrings(first.bytes, second.bytes);
}

test "daemon: a disk cache hit answers identically to a fresh lint" {
    const std = @import("std");
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const sendRequest = @import("../tests/server/connection.zig").sendRequest;
    const fixtures = @import("../tests/server/utils.zig");
    const protocol = @import("protocol.zig");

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

    const request: protocol.Request = .{
        .language = "ts",
        .filename = "/proj/clean.ts",
        .source = "const x: string = \"ok\";",
    };

    const cold = try sendRequest(ctx, a, request);
    const warm = try sendRequest(ctx, a, request);

    try std.testing.expect(cold.response.report.?.clean);
    try std.testing.expect(warm.response.report.?.clean);
    try std.testing.expectEqualStrings(cold.bytes, warm.bytes);
}
