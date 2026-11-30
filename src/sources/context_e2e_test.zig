test "context: project kata rule lints through the engine" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const no_zzz_rule =
        \\rule no-zzz {
        \\  lang ts
        \\  match identifier @match
        \\  where { text(@match) == "zzz" }
        \\  emit @match { message "zzz is banned" }
        \\}
    ;
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    no-zzz:\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/no-zzz.kata", .data = no_zzz_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const diags = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("no-zzz", diags[0].rule_id);
    try std.testing.expectEqualStrings("zzz is banned", diags[0].message);
}

test "context: undeclared project kata rule stays inactive" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const no_zzz_rule =
        \\rule no-zzz {
        \\  lang ts
        \\  match identifier @match
        \\  where { text(@match) == "zzz" }
        \\  emit @match { message "zzz is banned" }
        \\}
    ;
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/no-zzz.kata", .data = no_zzz_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const diags = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "context: project composition rule lints through the engine" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const outside_logger_rule =
        \\rule console-outside-logger {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @obj
        \\    }
        \\  }
        \\  where {
        \\    text(@obj) == "console"
        \\    not inside @match class_declaration {
        \\      name: type_identifier @name
        \\      where {
        \\        text(@name) == "Logger"
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "console is only allowed inside Logger" }
        \\}
    ;
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    console-outside-logger:\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/console-outside-logger.kata", .data = outside_logger_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const diags = try ctx.engine.lint(gpa, "console.log(1);\nclass Logger { log() { console.log(2); } }\n", .ts, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("console-outside-logger", diags[0].rule_id);
    try std.testing.expectEqualStrings("console is only allowed inside Logger", diags[0].message);
    try std.testing.expectEqual(@as(u32, 0), diags[0].range.start.line);
}

test "context: config severity warn demotes rule diagnostics" {
    const std = @import("std");
    const lint = @import("engine");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const no_zzz_rule =
        \\rule no-zzz {
        \\  lang ts
        \\  match identifier @match
        \\  where { text(@match) == "zzz" }
        \\  emit @match { message "zzz is banned" }
        \\}
    ;
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    no-zzz:\n      severity: warn\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/no-zzz.kata", .data = no_zzz_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const diags = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(lint.diagnostic.Severity.warn, diags[0].severity);
}

test "context: config severity error promotes a dsl warn rule" {
    const std = @import("std");
    const lint = @import("engine");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const no_zzz_warn_rule =
        \\rule no-zzz {
        \\  lang ts
        \\  severity warn
        \\  match identifier @match
        \\  where { text(@match) == "zzz" }
        \\  emit @match { message "zzz is banned" }
        \\}
    ;
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    no-zzz:\n      severity: error\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/no-zzz.kata", .data = no_zzz_warn_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const diags = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(lint.diagnostic.Severity.@"error", diags[0].severity);
}

test "context: config exclude glob suppresses rule diagnostics for matching paths" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const no_zzz_rule =
        \\rule no-zzz {
        \\  lang ts
        \\  match identifier @match
        \\  where { text(@match) == "zzz" }
        \\  emit @match { message "zzz is banned" }
        \\}
    ;
    const yaml =
        "rules:\n" ++
        "  ts:\n" ++
        "    no-zzz:\n" ++
        "      exclude:\n" ++
        "        - 'src/gen/**'\n";
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = yaml });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/no-zzz.kata", .data = no_zzz_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const excluded = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, "src/gen/a.ts");
    defer gpa.free(excluded);
    try std.testing.expectEqual(@as(usize, 0), excluded.len);

    const kept = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, "src/main.ts");
    defer gpa.free(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
}

test "context: dsl warn severity stays without config severity" {
    const std = @import("std");
    const lint = @import("engine");
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    const no_zzz_warn_rule =
        \\rule no-zzz {
        \\  lang ts
        \\  severity warn
        \\  match identifier @match
        \\  where { text(@match) == "zzz" }
        \\  emit @match { message "zzz is banned" }
        \\}
    ;
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    no-zzz:\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/no-zzz.kata", .data = no_zzz_warn_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    const diags = try ctx.engine.lint(gpa, "const zzz = 1;\n", .ts, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(lint.diagnostic.Severity.warn, diags[0].severity);
}

test "context: project fact rule compiles through the resolver" {
    const std = @import("std");
    const lint = @import("engine");
    const test_fixture = @import("../test_fixture.zig");

    const isolation_fact_rule =
        \\rule repository-isolation {
        \\  kind project
        \\
        \\  match call @call
        \\
        \\  where {
        \\    endsWith(receiverType(@call), "Repository")
        \\    !endsWith(field(@call, container), "Repository")
        \\  }
        \\
        \\  emit @call {
        \\    message "repositories can only be called by repositories"
        \\  }
        \\}
    ;

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/project");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  project:\n    repository-isolation:\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/project/repository-isolation.kata", .data = isolation_fact_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try ctx.engine.prewarm();
    const fact_rules = ctx.engine.factRules();
    try std.testing.expectEqual(@as(usize, 1), fact_rules.len);
    try std.testing.expectEqualStrings("repository-isolation", fact_rules[0].id);
    try std.testing.expectEqual(lint.fact_rule.FactKind.call, fact_rules[0].fact);
    try std.testing.expectEqual(@as(usize, 2), fact_rules[0].predicates.len);
}

test "context: undeclared project fact rule stays inactive" {
    const std = @import("std");
    const test_fixture = @import("../test_fixture.zig");

    const isolation_fact_rule =
        \\rule repository-isolation {
        \\  kind project
        \\
        \\  match call @call
        \\
        \\  where {
        \\    endsWith(receiverType(@call), "Repository")
        \\    !endsWith(field(@call, container), "Repository")
        \\  }
        \\
        \\  emit @call {
        \\    message "repositories can only be called by repositories"
        \\  }
        \\}
    ;

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/project");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/project/repository-isolation.kata", .data = isolation_fact_rule });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try ctx.engine.prewarm();
    try std.testing.expectEqual(@as(usize, 0), ctx.engine.factRules().len);
}
