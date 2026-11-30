test "check: baseline rule files retain their language scope, including combined directories" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const commitTree = @import("../tests/cli/repository.zig").commitTree;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const cases = .{
        .{ .scope = "tsx", .outcome = Exit.clean },
        .{ .scope = "ts+tsx", .outcome = Exit.violations },
        .{ .scope = "project", .outcome = Exit.clean },
    };
    inline for (cases) |case| {
        const project = try TmpProject.init();
        defer project.deinit();
        try commitTree(gpa, io, project.tmp.dir, &.{
            .{ .path = ".kata/rules/" ++ case.scope ++ "/no-as-any.kata", .data = test_fixture.no_as_any_rule },
            .{ .path = ".kata/rules.yaml", .data = "rules:\n  ts:\n    no-as-any:\n" },
        });
        try project.tmp.dir.createDirPath(io, ".kata/rules/ts");
        try project.tmp.dir.writeFile(io, .{ .sub_path = ".kata/rules/ts/no-as-any.kata", .data = test_fixture.no_as_any_rule });
        try project.tmp.dir.writeFile(io, .{ .sub_path = "new.ts", .data = "const x = foo as any;\n" });

        var terminal: TestEnv = .init("");
        defer terminal.deinit();
        const filename = try std.fmt.allocPrintSentinel(terminal.arena.allocator(), "{s}/new.ts", .{project.root}, 0);
        try std.testing.expectEqual(case.outcome, try dispatch(terminal.env(), &.{ "check", filename, "--json", "--baseline", "HEAD" }));
        const parsed = try std.json.parseFromSlice(std.json.Value, terminal.arena.allocator(), terminal.out.written(), .{ .allocate = .alloc_always });
        const files = parsed.value.object.get("files").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), files.len);
        const diagnostics = files[0].object.get("diagnostics").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
        try std.testing.expectEqualStrings("no-as-any", diagnostics[0].object.get("rule_id").?.string);
        try std.testing.expectEqualStrings(if (case.outcome == .clean) "warn" else "error", diagnostics[0].object.get("severity").?.string);
        try std.testing.expectEqual(case.outcome == .clean, diagnostics[0].object.get("demoted").?.bool);
    }
}

test "check: baseline resolves the selected repository for relative and absolute targets" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const commitTree = @import("../tests/cli/repository.zig").commitTree;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();
    try commitTree(gpa, io, project.tmp.dir, &.{
        .{ .path = "src/a.ts", .data = "" },
        .{ .path = ".kata/rules.yaml", .data = "" },
    });
    try test_fixture.runGit(gpa, io, project.tmp.dir, &.{ "git", "tag", "baseline-target-only" });

    var paths = std.heap.ArenaAllocator.init(gpa);
    defer paths.deinit();
    const arena = paths.allocator();
    const cwd = try std.process.currentPathAlloc(io, arena);
    const absolute = try std.fs.path.resolve(arena, &.{ cwd, project.root, "src/a.ts" });
    const nested = try std.fmt.allocPrint(arena, "{s}/src/../src", .{project.root});

    for ([_][]const u8{ project.root, absolute, nested }) |target| {
        var terminal: TestEnv = .init("");
        defer terminal.deinit();
        try std.testing.expectEqual(Exit.clean, try dispatch(terminal.env(), &.{ "check", try terminal.arena.allocator().dupeZ(u8, target), "--baseline", "baseline-target-only", "--text" }));
        try std.testing.expectEqualStrings("checked 1 files, 0 violations, 0 warnings\n", terminal.out.written());
        try std.testing.expectEqualStrings("", terminal.err.written());
    }
}

test "dispatch: a clean cache entry cannot cross languages for the same input" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.createDirPath(io, ".kata");
    try project.tmp.dir.writeFile(io, .{ .sub_path = ".kata/rules.yaml", .data = "cache: true\nrules:\n  ts:\n    no-as-any:\n" });

    const source = "const x = foo as any;\n";
    var go: TestEnv = .init(source);
    defer go.deinit();
    const filename = try go.arena.allocator().dupeZ(u8, try project.path("a.ts"));
    const cache = try project.path("cache");
    const socket = try project.path("absent.sock");
    try go.environ.put("XDG_CACHE_HOME", cache);
    try go.environ.put("KATA_SOCKET", socket);
    try std.testing.expectEqual(Exit.clean, try dispatch(go.env(), &.{ "--lang=go", "--filename", filename }));
    try std.testing.expectEqualStrings("", go.err.written());

    var ts: TestEnv = .init(source);
    defer ts.deinit();
    try ts.environ.put("XDG_CACHE_HOME", cache);
    try ts.environ.put("KATA_SOCKET", socket);
    try std.testing.expectEqual(Exit.violations, try dispatch(ts.env(), &.{ "--lang=ts", "--filename", filename }));
    try std.testing.expectEqualStrings("", ts.err.written());

    var uncached: TestEnv = .init(source);
    defer uncached.deinit();
    try uncached.environ.put("KATA_SOCKET", socket);
    try std.testing.expectEqual(Exit.violations, try dispatch(uncached.env(), &.{ "--lang=ts", "--filename", filename }));
    try std.testing.expectEqualStrings(uncached.out.written(), ts.out.written());
}

test "dispatch: baseline settings for TSX do not demote new TypeScript errors" {
    const std = @import("std");
    const commitTree = @import("../tests/cli/repository.zig").commitTree;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const project = try TmpProject.init();
    defer project.deinit();
    try commitTree(gpa, io, project.tmp.dir, &.{.{
        .path = ".kata/rules.yaml",
        .data = "rules:\n  ts:\n    no-as-any:\n  tsx:\n    no-as-any:\n      enabled: false\n",
    }});
    try project.tmp.dir.writeFile(io, .{ .sub_path = "new.ts", .data = "const x = foo as any;\n" });

    var baseline: TestEnv = .init("");
    defer baseline.deinit();
    const filename = try baseline.arena.allocator().dupeZ(u8, try project.path("new.ts"));
    try std.testing.expectEqual(Exit.violations, try dispatch(baseline.env(), &.{ "check", filename, "--text", "--baseline", "HEAD" }));
    try std.testing.expectEqualStrings("", baseline.err.written());

    var absolute: TestEnv = .init("");
    defer absolute.deinit();
    try std.testing.expectEqual(Exit.violations, try dispatch(absolute.env(), &.{ "check", filename, "--text" }));
    try std.testing.expectEqualStrings(absolute.out.written(), baseline.out.written());
}

test "dispatch: daemon root loads project rules before starting the server" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.createDirPath(io, ".kata/rules/project");
    try project.tmp.dir.writeFile(io, .{ .sub_path = ".kata/rules.yaml", .data = "rules:\n  project:\n    review-import:\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = ".kata/rules/project/review-import.kata", .data =
        \\rule review-import {
        \\  kind project
        \\  match import @i
        \\  emit @i { message "import found" }
        \\}
    });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "export const x = 1;\n" });

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const arena = terminal.arena.allocator();
    const root = try arena.dupeZ(u8, project.root);
    const cwd = try std.process.currentPathAlloc(io, arena);
    const socket = try std.fs.path.resolve(arena, &.{ cwd, try project.path("daemon.sock") });
    try terminal.environ.put("KATA_SOCKET", socket);
    const address = try std.Io.net.UnixAddress.init(socket);
    var listening = try address.listen(io, .{});
    defer listening.deinit(io);

    try std.testing.expectEqual(Exit.clean, try dispatch(terminal.env(), &.{ "daemon", "--root", root }));
    try std.testing.expectEqualStrings("kata daemon already running\n", terminal.err.written());
    try std.testing.expectEqualStrings("", terminal.out.written());
}
