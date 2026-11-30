test "test rules: fixture with satisfied expectations passes" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect: flag-any\n" ++
        "const x = foo as any;\n" ++
        "const ok: string = \"1\";\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: interleaved rules satisfy expectations regardless of order" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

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
    var fixture = try RuleProject.init("aaa-const.kata", aaa_const_rule, "// kata-expect: zzz-call\n" ++
        "foo();\n" ++
        "// kata-expect: aaa-const\n" ++
        "const x = 1;\n" ++
        "// kata-expect: zzz-call\n" ++
        "bar();\n");
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "rules/ts/zzz-call.kata", .data = zzz_call_rule });

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: expected rule that never fires reports missing" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect: flag-any\n" ++
        "const ok: string = \"1\";\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:2 missing [flag-any]\ntested 1 fixtures, 1 failures\n");
}

test "test rules: diagnostic on an unannotated line reports unexpected" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "const x = foo as any;\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:1 unexpected [flag-any]\ntested 1 fixtures, 1 failures\n");
}

test "test rules: rule that fails to compile is invalid" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;

    var fixture = try RuleProject.init("broken.kata",
        \\rule broken {
        \\  lang ts
        \\  match as_expression @match
        \\  where { text(@ghost) == "x" }
        \\  emit @match { message "x" }
        \\}
    , "const ok: string = \"1\";\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectError(error.InternalReported, outcome);
    try std.testing.expectEqualStrings(
        "kata test: rule ts/broken: unknown capture\n",
        fixture.cli.err.written(),
    );
}

test "test rules: combined language dir runs fixtures for each extension" {
    const std = @import("std");
    const TestEnv = @import("../tests/cli/env.zig").TestEnv;
    const TmpProject = @import("../tests/fs/utils.zig").TmpProject;
    const dispatch = @import("app.zig").dispatch;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    const io = std.testing.io;
    const project = try TmpProject.init();
    defer project.deinit();
    var terminal: TestEnv = .init("");
    defer terminal.deinit();

    try project.tmp.dir.createDirPath(io, "rules/ts+tsx/tests");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "rules/ts+tsx/flag-any.kata", .data = flag_any_rule });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "rules/ts+tsx/tests/sample.ts", .data = "// kata-expect: flag-any\nconst x = foo as any;\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "rules/ts+tsx/tests/widget.tsx", .data = "// kata-expect: flag-any\nconst y = bar as any;\n" });

    const rules_dir = try std.fmt.allocPrintSentinel(terminal.arena.allocator(), "{s}/rules", .{project.root}, 0);

    const outcome = dispatch(terminal.env(), &.{ "test", rules_dir });

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 2 fixtures, 0 failures\n", terminal.out.written());
}

test "test rules: annotation lines are exempt from diagnostics" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const no_comments_rule =
        \\rule no-comments {
        \\  lang ts
        \\  match comment @match
        \\  emit @match { message "comments are not allowed" }
        \\}
    ;

    var fixture = try RuleProject.init("no-comments.kata", no_comments_rule, "// kata-expect: no-comments\n" ++
        "// a forbidden comment\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: duplicate expectations cover duplicate diagnostics on one line" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect: flag-any, flag-any\n" ++
        "const pair = [foo as any, bar as any];\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: stacked annotations bind to the next code line" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect: flag-any\n" ++
        "// kata-expect: flag-any\n" ++
        "const pair = [foo as any, bar as any];\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: annotation on the last line reports dangling" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "const ok: string = \"1\";\n" ++
        "// kata-expect: flag-any\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:2 dangling kata-expect annotation\ntested 1 fixtures, 1 failures\n");
}

test "test rules: annotation without rule ids reports a failure" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect:\n" ++
        "const ok: string = \"1\";\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:1 empty kata-expect annotation\ntested 1 fixtures, 1 failures\n");
}

test "test rules: tab-separated annotation ids are recognized" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect:\tflag-any\n" ++
        "const x = foo as any;\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
}

test "test rules: a single expectation does not cover two diagnostics" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect: flag-any\n" ++
        "const pair = [foo as any, bar as any];\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:2 unexpected [flag-any]\ntested 1 fixtures, 1 failures\n");
}

test "test rules: kata rule with invalid syntax is invalid" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;

    var fixture = try RuleProject.init("broken.kata", "rule broken {\n  lang ts\n", "const ok = 1;\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectError(error.InternalReported, outcome);
    try std.testing.expectEqualStrings(
        "kata test: rule ts/broken: line 3, column 1: invalid rule syntax\n",
        fixture.cli.err.written(),
    );
}

test "test rules: composition rule fixtures run through the same fixture runner" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const kata_composition_rule =
        \\rule no-empty-catch {
        \\  lang ts
        \\  match catch_clause @match {
        \\    body: statement_block @body
        \\  }
        \\  where {
        \\    not has @body [throw_statement, call_expression]
        \\  }
        \\  emit @match { message "catch block must handle or rethrow the error" }
        \\}
    ;

    var fixture = try RuleProject.init("no-empty-catch.kata", kata_composition_rule, "// kata-expect: no-empty-catch\n" ++
        "try { a(); } catch (e) {}\n" ++
        "try { b(); } catch (e) { rethrow(e); }\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: matching kata-expect-fix passes" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const parseint_fix_rule = @embedFile("../tests/cli/rules/safe-parseint.kata");

    var fixture = try RuleProject.init("prefer-number-parseint.kata", parseint_fix_rule, "// kata-expect: prefer-number-parseint\n" ++
        "// kata-expect-fix: Number.parseInt\n" ++
        "const n = parseInt(x);\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: wrong fix replacement fails printing got and want" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const parseint_fix_rule = @embedFile("../tests/cli/rules/safe-parseint.kata");

    var fixture = try RuleProject.init("prefer-number-parseint.kata", parseint_fix_rule, "// kata-expect: prefer-number-parseint\n" ++
        "// kata-expect-fix: Number.parse\n" ++
        "const n = parseInt(x);\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:3 wrong fix \"Number.parseInt\" (expected \"Number.parse\")\ntested 1 fixtures, 1 failures\n");
}

test "test rules: kata-expect-fix without a fix reports missing fix" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const flag_any_rule = @embedFile("../tests/cli/rules/flag-any.kata");

    var fixture = try RuleProject.init("flag-any.kata", flag_any_rule, "// kata-expect: flag-any\n" ++
        "// kata-expect-fix: unknown\n" ++
        "const x = foo as any;\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:3 missing fix\ntested 1 fixtures, 1 failures\n");
}

test "test rules: empty kata-expect-fix matches a deletion fix" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const delete_call_rule =
        \\rule no-parseint {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where { text(@fn) == "parseInt" }
        \\  emit @match {
        \\    message "delete it"
        \\    fix safe ""
        \\  }
        \\}
    ;

    var fixture = try RuleProject.init("no-parseint.kata", delete_call_rule, "// kata-expect: no-parseint\n" ++
        "// kata-expect-fix:\n" ++
        "parseInt(x);\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("tested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}

test "test rules: dangling kata-expect-fix annotation fails" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const parseint_fix_rule = @embedFile("../tests/cli/rules/safe-parseint.kata");

    var fixture = try RuleProject.init("prefer-number-parseint.kata", parseint_fix_rule, "const n = parseInt(y);\n" ++
        "// kata-expect-fix: Number.parseInt\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s}:2 dangling kata-expect-fix annotation\n" ++
        "{[file]s}:1 unexpected [prefer-number-parseint]\n" ++
        "warning: rule prefer-number-parseint declares a fix but no fixture asserts it\n" ++
        "tested 1 fixtures, 2 failures\n");
}

test "test rules: a fix that breaks parsing fails naming the rule" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const broken_fix_rule =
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

    var fixture = try RuleProject.init("prefer-number-parseint.kata", broken_fix_rule, "// kata-expect: prefer-number-parseint\n" ++
        "// kata-expect-fix: )(\n" ++
        "const n = parseInt(x);\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s} fix introduces a syntax error [prefer-number-parseint]\ntested 1 fixtures, 1 failures\n");
}

test "test rules: a fix that never converges fails naming the rule" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const identity_fix_rule =
        \\rule prefer-number-parseint {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where { text(@fn) == "parseInt" }
        \\  emit @match {
        \\    message "Prefer Number.parseInt"
        \\    fix safe @fn "parseInt"
        \\  }
        \\}
    ;

    var fixture = try RuleProject.init("prefer-number-parseint.kata", identity_fix_rule, "// kata-expect: prefer-number-parseint\n" ++
        "// kata-expect-fix: parseInt\n" ++
        "const n = parseInt(x);\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.violations, try outcome);
    try fixture.expectOutput("{[file]s} fixes do not converge [prefer-number-parseint]\ntested 1 fixtures, 1 failures\n");
}

test "test rules: a fix rule without any kata-expect-fix warns without failing" {
    const std = @import("std");
    const RuleProject = @import("../tests/cli/rule_project.zig").RuleProject;
    const Exit = @import("exit.zig").Exit;

    const parseint_fix_rule = @embedFile("../tests/cli/rules/safe-parseint.kata");

    var fixture = try RuleProject.init("prefer-number-parseint.kata", parseint_fix_rule, "// kata-expect: prefer-number-parseint\n" ++
        "const n = parseInt(x);\n");
    defer fixture.deinit();

    const outcome = fixture.run();

    try std.testing.expectEqual(Exit.clean, try outcome);
    try std.testing.expectEqualStrings("warning: rule prefer-number-parseint declares a fix but no fixture asserts it\ntested 1 fixtures, 0 failures\n", fixture.cli.out.written());
}
