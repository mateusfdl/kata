test "query: inline rule matches in a file target" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const as_any_query = @embedFile("../tests/cli/rules/as-any-query.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = foo as any;\n" });

    const target = try project.path("a.ts");

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = dispatch(terminal.env(), &.{ "query", as_any_query, try terminal.arena.allocator().dupeZ(u8, target), "--lang=ts", "--text" });

    try std.testing.expectEqual(Exit.violations, try outcome);
    const expected = try std.fmt.allocPrint(
        gpa,
        "{s}:1:11 [query] found as any\nchecked 1 files, 1 violations, 0 warnings\n",
        .{target},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, terminal.out.written());
}

test "query: where predicate and interpolation across a directory" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const complexity_query =
        \\rule query {
        \\  lang ts
        \\  match function_declaration @match
        \\  where { complexity(@match) > 2 }
        \\  emit @match { message "complexity {complexity(@match)} exceeds 2" }
        \\}
    ;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{
        .sub_path = "complex.ts",
        .data = "function f(a: number) {\n" ++
            "  if (a > 1) { return 1; }\n" ++
            "  if (a > 2) { return 2; }\n" ++
            "  if (a > 3) { return 3; }\n" ++
            "  return 0;\n" ++
            "}\n",
    });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "simple.ts", .data = "function g() { return 0; }\n" });

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = dispatch(terminal.env(), &.{ "query", complexity_query, try terminal.arena.allocator().dupeZ(u8, project.root), "--lang=ts", "--text" });

    try std.testing.expectEqual(Exit.violations, try outcome);
    const expected = try std.fmt.allocPrint(
        gpa,
        "{s}/complex.ts:1:1 [query] complexity 4 exceeds 2\nchecked 2 files, 1 violations, 0 warnings\n",
        .{project.root},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, terminal.out.written());
}

test "query: clean when nothing matches" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const as_any_query = @embedFile("../tests/cli/rules/as-any-query.kata");

    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x: string = \"ok\";\n" });

    const target = try project.path("a.ts");

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = dispatch(terminal.env(), &.{ "query", as_any_query, try terminal.arena.allocator().dupeZ(u8, target), "--lang=ts", "--text" });

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("checked 1 files, 0 violations, 0 warnings\n", terminal.out.written());
}

test "query: comma-separated languages apply to each" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const as_any_query = @embedFile("../tests/cli/rules/as-any-query.kata");

    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = foo as any;\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "b.tsx", .data = "const y = bar as any;\n" });

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = dispatch(terminal.env(), &.{ "query", as_any_query, try terminal.arena.allocator().dupeZ(u8, project.root), "--lang=ts,tsx", "--text" });

    try std.testing.expectEqual(Exit.violations, try outcome);
    try std.testing.expect(std.mem.indexOf(u8, terminal.out.written(), "a.ts:1:11 [query] found as any") != null);
    try std.testing.expect(std.mem.indexOf(u8, terminal.out.written(), "b.tsx:1:11 [query] found as any") != null);
    try std.testing.expect(std.mem.indexOf(u8, terminal.out.written(), "checked 2 files, 2 violations, 0 warnings") != null);
}

test "query: duplicate languages are deduplicated" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const as_any_query = @embedFile("../tests/cli/rules/as-any-query.kata");

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const project = try TmpProject.init();
    defer project.deinit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "a.ts", .data = "const x = foo as any;\n" });

    var terminal: TestEnv = .init("");
    defer terminal.deinit();
    const outcome = dispatch(terminal.env(), &.{ "query", as_any_query, try terminal.arena.allocator().dupeZ(u8, project.root), "--lang=ts,ts", "--text" });

    try std.testing.expectEqual(Exit.violations, try outcome);
    const expected = try std.fmt.allocPrint(
        gpa,
        "{s}/a.ts:1:11 [query] found as any\nchecked 1 files, 1 violations, 0 warnings\n",
        .{project.root},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, terminal.out.written());
}
