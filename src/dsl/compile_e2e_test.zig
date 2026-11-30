test "compile: dsl no-console produces one diagnostic" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const kata_no_console =
        \\rule no-console {
        \\  lang ts
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @receiver
        \\    }
        \\  }
        \\  where { text(@receiver) == "console" }
        \\  emit @match { message "console is not allowed" }
        \\}
    ;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var kata_compiled = try runtime.compileRule(gpa, arena.allocator(), .ts, kata_no_console);
    defer kata_compiled.deinit();

    const source = "console.log(\"x\");\nfoo.bar(1);\n";
    const kata_diags = try runtime.runRule(gpa, &kata_compiled, .ts, source, null);
    defer gpa.free(kata_diags);

    try std.testing.expectEqual(@as(usize, 1), kata_diags.len);
    try std.testing.expectEqualStrings("no-console", kata_diags[0].rule_id);
    try std.testing.expectEqualStrings("console is not allowed", kata_diags[0].message);
    try std.testing.expectEqual(@as(u32, 0), kata_diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 0), kata_diags[0].range.start.column);
    try std.testing.expectEqual(@as(u32, 16), kata_diags[0].range.end.column);
}

test "compile: emits from a non-match capture" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-console {
        \\  lang ts
        \\  match call_expression @call {
        \\    function: member_expression {
        \\      object: identifier @receiver
        \\      property: property_identifier @method
        \\    }
        \\  }
        \\  where { text(@receiver) == "console" }
        \\  emit @method { message "console is not allowed" }
        \\}
    );
    defer compiled.deinit();

    const diags = try runtime.runRule(gpa, &compiled, .ts, "console.log(1);\n", null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(@as(u32, 8), diags[0].range.start.column);
    try std.testing.expectEqual(@as(u32, 11), diags[0].range.end.column);
}

test "compile: applies severity and exclude paths" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");
    const diagnostic = @import("engine").diagnostic;

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-console {
        \\  lang ts
        \\  severity warn
        \\  exclude paths "vendor/**"
        \\  match call_expression @match {
        \\    function: member_expression {
        \\      object: identifier @receiver
        \\    }
        \\  }
        \\  where { text(@receiver) == "console" }
        \\  emit @match { message "no console" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(diagnostic.Severity.warn, compiled.patterns[0].meta.severity);

    const excluded = try runtime.runRule(gpa, &compiled, .ts, "console.log(1);\n", "vendor/x.ts");
    defer gpa.free(excluded);
    try std.testing.expectEqual(@as(usize, 0), excluded.len);

    const included = try runtime.runRule(gpa, &compiled, .ts, "console.log(1);\n", "src/x.ts");
    defer gpa.free(included);
    try std.testing.expectEqual(@as(usize, 1), included.len);
}

test "compile: matches anonymous operator tokens" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-logical-and {
        \\  lang ts
        \\  match binary_expression @match {
        \\    operator: "&&"
        \\  }
        \\  emit @match { message "no &&" }
        \\}
    );
    defer compiled.deinit();

    const diags = try runtime.runRule(gpa, &compiled, .ts, "const x = a && b;\nconst y = a || b;\n", null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
}

test "compile: matches alternation node kinds" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-boolean-literal {
        \\  lang ts
        \\  match [true, false] @match
        \\  emit @match { message "no boolean literal" }
        \\}
    );
    defer compiled.deinit();

    const diags = try runtime.runRule(gpa, &compiled, .ts, "const x = true;\nconst y = 1;\n", null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
}

test "compile: matches a supertype across its concrete member kinds" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-declaration {
        \\  lang ts
        \\  match declaration @match
        \\  emit @match { message "no declaration" }
        \\}
    );
    defer compiled.deinit();

    const source = "class C {}\nconst x = 1;\nfunction f() {}\nx + 1;\n";
    const diags = try runtime.runRule(gpa, &compiled, .ts, source, null);
    defer gpa.free(diags);

    try std.testing.expectEqual(@as(usize, 3), diags.len);
    try std.testing.expectEqual(@as(u32, 0), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 1), diags[1].range.start.line);
    try std.testing.expectEqual(@as(u32, 2), diags[2].range.start.line);
}

test "compile: distributes field patterns over alternation branches" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule ctx-first {
        \\  lang go
        \\  match [function_declaration, method_declaration] {
        \\    parameters: parameter_list {
        \\      child: parameter_declaration
        \\      child: parameter_declaration @match {
        \\        type: qualified_type {
        \\          package: package_identifier @pkg
        \\          name: type_identifier @typ
        \\        }
        \\      }
        \\    }
        \\  }
        \\  where {
        \\    text(@pkg) == "context"
        \\    text(@typ) == "Context"
        \\  }
        \\  emit @match { message "context must come first" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "import \"context\"\n\n" ++
        "func bad(id string, ctx context.Context) error { return nil }\n\n" ++
        "func (s Svc) alsoBad(id string, ctx context.Context) error { return nil }\n\n" ++
        "func clean(ctx context.Context) (Result, context.Context, error) { return Result{}, ctx, nil }\n";
    const diags = try runtime.runRule(arena.allocator(), &compiled, .go, src, null);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqualStrings("context must come first", diags[0].message);
    try std.testing.expectEqual(@as(u32, 4), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 6), diags[1].range.start.line);
}

test "compile: distributes fields over an alternation inside a field pattern" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule block-bodied-value {
        \\  lang ts
        \\  match variable_declarator @match {
        \\    value: [arrow_function, function_expression] {
        \\      body: statement_block @body
        \\    }
        \\  }
        \\  emit @match { message "function value" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "const f = () => { return 1; };\n" ++
        "const g = function () { return 2; };\n" ++
        "const h = () => 3;\n" ++
        "const i = 4;\n";
    const diags = try runtime.runRule(gpa, &compiled, .ts, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqual(@as(u32, 0), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 1), diags[1].range.start.line);
}

test "compile: fragments expand into working rules" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\pattern repoReceiver = [type_identifier @recv, pointer_type { child: type_identifier @recv }]
        \\rule repo-receiver {
        \\  lang go
        \\  match method_declaration @match {
        \\    receiver: parameter_list {
        \\      child: parameter_declaration {
        \\        type: $repoReceiver
        \\      }
        \\    }
        \\  }
        \\  where { matches(text(@recv), "Repository$") }
        \\  emit @match { message "repo method" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "type UserRepository struct{}\n\n" ++
        "func (r UserRepository) FindValue(id string) string { return id }\n\n" ++
        "func (r *UserRepository) FindPointer(id string) string { return id }\n\n" ++
        "type OrderService struct{}\n\n" ++
        "func (s *OrderService) Create(id string) string { return id }\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqual(@as(u32, 4), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 6), diags[1].range.start.line);
}

test "compile: fragments shared across rule blocks in one file" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\pattern callable = [function_declaration, method_declaration]
        \\rule no-untyped-callables {
        \\  lang go
        \\  match $callable @match {
        \\    !result
        \\  }
        \\  emit @match { message "callable has no result" }
        \\}
        \\rule no-callable-bodies {
        \\  lang go
        \\  match $callable @match {
        \\    body: block @body
        \\  }
        \\  where { length(@body) > 3 }
        \\  emit @match { message "callable body too long" }
        \\}
    );
    defer compiled.deinit();

    try std.testing.expectEqual(@as(usize, 2), compiled.patterns.len);

    const src =
        "package main\n\n" ++
        "func untyped() {}\n\n" ++
        "func typed() int { return 1 }\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("callable has no result", diags[0].message);
}

test "compile: negated fields match nodes lacking the field" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule no-return-type {
        \\  lang go
        \\  match function_declaration @match {
        \\    name: identifier @name
        \\    !result
        \\  }
        \\  emit @match { message "function has no result" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "func typed() int { return 1 }\n\n" ++
        "func untyped() {}\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(@as(u32, 4), diags[0].range.start.line);
}

test "compile: distributes negated fields over alternation branches" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule no-return-type {
        \\  lang go
        \\  match [function_declaration, method_declaration] @match {
        \\    !result
        \\  }
        \\  emit @match { message "callable has no result" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "type Svc struct{}\n\n" ++
        "func typed() int { return 1 }\n\n" ++
        "func untyped() {}\n\n" ++
        "func (s Svc) Typed() int { return 1 }\n\n" ++
        "func (s Svc) Untyped() {}\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqual(@as(u32, 6), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 10), diags[1].range.start.line);
}

test "compile: negated fields work in nested matchers" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule has-untyped-function {
        \\  lang go
        \\  match source_file @match
        \\  where {
        \\    has @match function_declaration { !result }
        \\  }
        \\  emit @match { message "file has an untyped function" }
        \\}
    );
    defer compiled.deinit();

    const with_untyped = "package main\n\nfunc untyped() {}\n";
    const flagged = try runtime.runRule(gpa, &compiled, .go, with_untyped, null);
    defer gpa.free(flagged);
    try std.testing.expectEqual(@as(usize, 1), flagged.len);

    const all_typed = "package main\n\nfunc typed() int { return 1 }\n";
    const clean = try runtime.runRule(gpa, &compiled, .go, all_typed, null);
    defer gpa.free(clean);
    try std.testing.expectEqual(@as(usize, 0), clean.len);
}

test "compile: subtree alternation branches bind captures" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule repo-receiver {
        \\  lang go
        \\  match method_declaration @match {
        \\    receiver: parameter_list {
        \\      child: parameter_declaration {
        \\        type: [type_identifier @recv, pointer_type { child: type_identifier @recv }]
        \\      }
        \\    }
        \\  }
        \\  where { matches(text(@recv), "Repository$") }
        \\  emit @match { message "method on {text(@recv)}" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "type UserRepository struct{}\n\n" ++
        "func (r UserRepository) FindValue(id string) string { return id }\n\n" ++
        "func (r *UserRepository) FindPointer(id string) string { return id }\n\n" ++
        "type OrderService struct{}\n\n" ++
        "func (s *OrderService) Create(id string) string { return id }\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    defer for (diags) |d| gpa.free(d.message);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqualStrings("method on UserRepository", diags[0].message);
    try std.testing.expectEqualStrings("method on UserRepository", diags[1].message);
    try std.testing.expectEqual(@as(u32, 4), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 6), diags[1].range.start.line);
}

test "compile: distributes shared fields after branch fields" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule named-callable {
        \\  lang go
        \\  match [
        \\    function_declaration { name: identifier @name },
        \\    method_declaration { name: field_identifier @name },
        \\  ] @match {
        \\    body: block
        \\  }
        \\  where { startsWith(text(@name), "Handle") }
        \\  emit @match { message "callable {text(@name)}" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "func HandleUser() {}\n\n" ++
        "func ignored() {}\n\n" ++
        "type Svc struct{}\n\n" ++
        "func (s Svc) HandleOrder() {}\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    defer for (diags) |d| gpa.free(d.message);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqualStrings("callable HandleUser", diags[0].message);
    try std.testing.expectEqualStrings("callable HandleOrder", diags[1].message);
}

test "compile: matches anonymous alternation branches" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-logical-operators {
        \\  lang ts
        \\  match binary_expression @match {
        \\    operator: ["&&", "||"]
        \\  }
        \\  emit @match { message "no logical operators" }
        \\}
    );
    defer compiled.deinit();

    const src = "const x = a && b;\nconst y = a || b;\nconst z = a + b;\n";
    const diags = try runtime.runRule(gpa, &compiled, .ts, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "compile: partial branch captures fail predicates closed" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule pointer-repo-receiver {
        \\  lang go
        \\  match method_declaration @match {
        \\    receiver: parameter_list {
        \\      child: parameter_declaration {
        \\        type: [type_identifier, pointer_type { child: type_identifier @inner }]
        \\      }
        \\    }
        \\  }
        \\  where { matches(text(@inner), "Repository$") }
        \\  emit @match { message "pointer repo receiver" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "type UserRepository struct{}\n\n" ++
        "func (r UserRepository) FindValue(id string) string { return id }\n\n" ++
        "func (r *UserRepository) FindPointer(id string) string { return id }\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(@as(u32, 6), diags[0].range.start.line);
}

test "compile: nested matchers accept subtree alternation branches" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule returns-literal {
        \\  lang go
        \\  match function_declaration @match {
        \\    name: identifier @name
        \\  }
        \\  where {
        \\    has @match [return_statement { child: expression_list }, go_statement]
        \\  }
        \\  emit @match { message "returns or spawns" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "func withReturn() int { return 1 }\n\n" ++
        "func withGo() { go withReturn() }\n\n" ++
        "func bare() {}\n";
    const diags = try runtime.runRule(gpa, &compiled, .go, src, null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "compile: any group matches when either composition holds" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule contextual-panic {
        \\  lang go
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    text(@fn) == "panic"
        \\    any {
        \\      inside @match if_statement
        \\      inside @match for_statement
        \\    }
        \\  }
        \\  emit @match { message "contextual panic" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "func a(x bool) {\n" ++
        "\tif x {\n" ++
        "\t\tpanic(\"in if\")\n" ++
        "\t}\n" ++
        "\tfor {\n" ++
        "\t\tpanic(\"in for\")\n" ++
        "\t}\n" ++
        "\tpanic(\"bare\")\n" ++
        "}\n";
    const diags = try runtime.runRule(arena.allocator(), &compiled, .go, src, null);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqual(@as(u32, 4), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 7), diags[1].range.start.line);
}

test "compile: all groups nested in any evaluate as conjunctions" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule guarded-calls {
        \\  lang go
        \\  match call_expression @match {
        \\    function: identifier @fn
        \\  }
        \\  where {
        \\    any {
        \\      all {
        \\        inside @match if_statement
        \\        text(@fn) == "panic"
        \\      }
        \\      text(@fn) == "recover"
        \\    }
        \\  }
        \\  emit @match { message "guarded call" }
        \\}
    );
    defer compiled.deinit();

    const src =
        "package main\n\n" ++
        "func a(x bool) {\n" ++
        "\tif x {\n" ++
        "\t\tpanic(\"guarded\")\n" ++
        "\t}\n" ++
        "\tpanic(\"bare\")\n" ++
        "\trecover()\n" ++
        "}\n";
    const diags = try runtime.runRule(arena.allocator(), &compiled, .go, src, null);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqual(@as(u32, 4), diags[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 7), diags[1].range.start.line);
}

test "compile: dialect specific kind compiles for ts and matches nothing" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const jsx_rule =
        \\rule no-jsx {
        \\  lang ts
        \\  match jsx_element @match
        \\  emit @match { message "no jsx" }
        \\}
    ;
    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts, jsx_rule);
    defer compiled.deinit();

    const diags = try runtime.runRule(gpa, &compiled, .ts, "const a = 1;\n", null);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "compile: follows filters diagnostics by later siblings" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .go,
        \\rule lock-without-unlock {
        \\  lang go
        \\  match expression_statement @match {
        \\    child: call_expression {
        \\      function: selector_expression {
        \\        field: field_identifier @method
        \\      }
        \\    }
        \\  }
        \\  where {
        \\    text(@method) == "Lock"
        \\    not follows @match expression_statement {
        \\      child: call_expression {
        \\        function: selector_expression {
        \\          field: field_identifier @unlock
        \\        }
        \\      }
        \\      where {
        \\        text(@unlock) == "Unlock"
        \\      }
        \\    }
        \\  }
        \\  emit @match { message "Lock without a following Unlock" }
        \\}
    );
    defer compiled.deinit();

    const guarded =
        \\package main
        \\func f() {
        \\    mu.Lock()
        \\    mu.Unlock()
        \\}
    ;
    const clean = try runtime.runRule(arena.allocator(), &compiled, .go, guarded, null);
    try std.testing.expectEqual(@as(usize, 0), clean.len);

    const leaked =
        \\package main
        \\func f() {
        \\    mu.Lock()
        \\    do()
        \\}
    ;
    const flagged = try runtime.runRule(arena.allocator(), &compiled, .go, leaked, null);
    try std.testing.expectEqual(@as(usize, 1), flagged.len);
    try std.testing.expectEqualStrings("lock-without-unlock", flagged[0].rule_id);
    try std.testing.expectEqual(@as(u32, 2), flagged[0].range.start.line);
}

test "compile: between filters diagnostics by what sits in the interval" {
    const std = @import("std");
    const runtime = @import("../tests/dsl/runtime.zig");

    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var compiled = try runtime.compileRule(gpa, arena.allocator(), .ts,
        \\rule no-await-in-transaction {
        \\  lang ts
        \\  match statement_block @block {
        \\    child: expression_statement @begin {
        \\      child: call_expression {
        \\        function: member_expression {
        \\          property: property_identifier @open
        \\        }
        \\      }
        \\    }
        \\    child: expression_statement @commit {
        \\      child: call_expression {
        \\        function: member_expression {
        \\          property: property_identifier @close
        \\        }
        \\      }
        \\    }
        \\  }
        \\  where {
        \\    text(@open) == "begin"
        \\    text(@close) == "commit"
        \\    between @begin @commit expression_statement @mid {
        \\      child: await_expression
        \\    }
        \\  }
        \\  emit @block { message "no await between begin and commit" }
        \\}
    );
    defer compiled.deinit();

    const clean = try runtime.runRule(arena.allocator(), &compiled, .ts, "async function f(){ tx.begin(); work(); tx.commit(); }", null);
    try std.testing.expectEqual(@as(usize, 0), clean.len);

    const flagged = try runtime.runRule(arena.allocator(), &compiled, .ts, "async function f(){ tx.begin(); await work(); tx.commit(); }", null);
    try std.testing.expectEqual(@as(usize, 1), flagged.len);
    try std.testing.expectEqualStrings("no-await-in-transaction", flagged[0].rule_id);

    const outside = try runtime.runRule(arena.allocator(), &compiled, .ts, "async function f(){ await work(); tx.begin(); tx.commit(); }", null);
    try std.testing.expectEqual(@as(usize, 0), outside.len);
}
