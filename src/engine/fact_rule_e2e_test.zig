test "fact rule: exists correlates facts across files and emits once per root" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "method-owner",
        \\rule method-owner {
        \\  kind project
        \\  match method @method
        \\  where {
        \\    exists class @owner {
        \\      where {
        \\        field(@owner, name) == field(@method, container)
        \\      }
        \\    }
        \\  }
        \\  emit @method { message "method has an owner" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "package domain\ntype User struct{}\n", .go, "domain/user.go"));
    try index.put(try engine.extractFacts(gpa, "package domain\ntype User struct{}\n", .go, "domain/user_copy.go"));
    try index.put(try engine.extractFacts(gpa, "package domain\nfunc (u *User) Save() {}\n", .go, "domain/user_methods.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, "domain/user_methods.go");

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("domain/user_methods.go", violations[0].path);
    try std.testing.expectEqualStrings("method has an owner", violations[0].diagnostic.message);
}

test "fact rule: not exists emits only roots without a correlated fact" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "missing-method-owner",
        \\rule missing-method-owner {
        \\  kind project
        \\  match method @method
        \\  where {
        \\    not exists class @owner {
        \\      where {
        \\        field(@owner, name) == field(@method, container)
        \\      }
        \\    }
        \\  }
        \\  emit @method { message "method has no owner" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "package domain\ntype User struct{}\n", .go, "domain/user.go"));
    try index.put(try engine.extractFacts(gpa, "package domain\nfunc (u *User) Save() {}\nfunc (o *Orphan) Save() {}\n", .go, "domain/methods.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqual(@as(u32, 2), violations[0].diagnostic.range.start.line);
}

test "fact rule: count correlates candidates with each root file" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "classes-per-file",
        \\rule classes-per-file {
        \\  kind project
        \\  match class @class
        \\  where {
        \\    count class @peer {
        \\      where {
        \\        field(@peer, path) == field(@class, path)
        \\      }
        \\    } > 1
        \\  }
        \\  emit @class { message "more than one class" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "package domain\ntype User struct{}\ntype Address struct{}\n", .go, "domain/user.go"));
    try index.put(try engine.extractFacts(gpa, "package domain\ntype Order struct{}\n", .go, "domain/order.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 2), violations.len);
    try std.testing.expectEqualStrings("domain/user.go", violations[0].path);
    try std.testing.expectEqualStrings("domain/user.go", violations[1].path);
}

test "fact rule: nested exists queries retain enclosing captures" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const user_repository_ts = @embedFile("../tests/engine/projects/user-repository.ts");
    const order_service_ts = @embedFile("../tests/engine/projects/order-service.ts");

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "resolved-call",
        \\rule resolved-call {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    exists typedDecl @decl {
        \\      where {
        \\        field(@decl, path) == field(@call, path)
        \\        field(@decl, name) == field(@call, receiver)
        \\        exists class @class {
        \\          where {
        \\            field(@class, name) == field(@decl, type)
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "resolved call" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, order_service_ts, .ts, "src/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/order-service.ts", violations[0].path);
}

test "fact rule: groups short circuit recursive project predicates" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "selected-methods",
        \\rule selected-methods {
        \\  kind project
        \\  match method @method
        \\  where {
        \\    any {
        \\      field(@method, name) == "Save"
        \\      all {
        \\        field(@method, name) == "Delete"
        \\        exists class @owner {
        \\          where {
        \\            field(@owner, name) == field(@method, container)
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\  emit @method { message "selected method" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "package domain\ntype User struct{}\nfunc (u *User) Save() {}\nfunc (u *User) Delete() {}\nfunc (u *User) Ignore() {}\n", .go, "domain/user.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 2), violations.len);
}

test "fact rule: not exists fails closed when candidate helpers are unknown" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "unknown-receiver",
        \\rule unknown-receiver {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    not exists call @candidate {
        \\      where {
        \\        receiverType(@candidate) == receiverType(@call)
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "receiver has no peer" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "function run(client) { client.send(1); }\n", .ts, "src/run.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "fact rule: empty queries fail closed when outer helpers are unknown" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "unknown-empty-query",
        \\rule unknown-empty-query {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    not exists class @owner {
        \\      where {
        \\        field(@owner, name) == receiverType(@call)
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "missing owner" }
        \\}
        \\rule unknown-empty-query {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    count class @owner {
        \\      where {
        \\        field(@owner, name) == receiverType(@call)
        \\      }
        \\    } == 0
        \\  }
        \\  emit @call { message "zero owners" }
        \\}
        \\rule unknown-empty-query {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    not exists class @owner {
        \\      where {
        \\        exists class @peer {
        \\          where {
        \\            field(@peer, name) == receiverType(@call)
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "nested missing owner" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "function run(client) { client.send(1); }\n", .ts, "src/run.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "fact rule: ordered scan stays definite when an earlier conjunct fails" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "ordered-scan",
        \\rule ordered-scan {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    not exists class @owner {
        \\      where {
        \\        field(@owner, name) == "DefinitelyMissing"
        \\        receiverType(@call) == field(@owner, name)
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "call has no definitely-missing owner" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    const source =
        "class Foo {}\n" ++
        "function run(client) {\n" ++
        "  client.send(1);\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, source, .ts, "src/run.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/run.ts", violations[0].path);
    try std.testing.expectEqualStrings("ordered-scan", violations[0].diagnostic.rule_id);
    try std.testing.expectEqualStrings("call has no definitely-missing owner", violations[0].diagnostic.message);
}

test "fact rule: a definite outer miss stays definite when another operand is unknown" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "definite-outer-miss",
        \\rule definite-outer-miss {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    not exists class @owner {
        \\      where {
        \\        field(@call, method) == "neverMatches"
        \\        receiverType(@call) == "Whatever"
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "missing owner" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "function run(client) { client.send(1); }\n", .ts, "src/run.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/run.ts", violations[0].path);
    try std.testing.expectEqualStrings("definite-outer-miss", violations[0].diagnostic.rule_id);
    try std.testing.expectEqualStrings("missing owner", violations[0].diagnostic.message);
}

test "fact rule: outer only definite miss passes without candidates" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "outer-only-miss",
        \\rule outer-only-miss {
        \\  kind project
        \\  match call @call
        \\  where {
        \\    not exists class @owner {
        \\      where {
        \\        field(@call, method) == "neverMatches"
        \\      }
        \\    }
        \\  }
        \\  emit @call { message "call has no matching owner" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    const source =
        "function run(client: Client) {\n" ++
        "  client.send(1);\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, source, .ts, "src/run.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/run.ts", violations[0].path);
    try std.testing.expectEqualStrings("outer-only-miss", violations[0].diagnostic.rule_id);
    try std.testing.expectEqualStrings("call has no matching owner", violations[0].diagnostic.message);
}

test "fact rule: count uses known bounds when some candidates are unknown" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "partial-count",
        \\rule partial-count {
        \\  kind project
        \\  match class @class
        \\  where {
        \\    count import @import {
        \\      where {
        \\        resolvedImportSource(@import) == "src/a"
        \\      }
        \\    } > 0
        \\  }
        \\  emit @class { message "definite match" }
        \\}
        \\rule partial-count {
        \\  kind project
        \\  match class @class
        \\  where {
        \\    count import @import {
        \\      where {
        \\        resolvedImportSource(@import) == "src/a"
        \\      }
        \\    } == 1
        \\  }
        \\  emit @class { message "uncertain exact count" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    const source = "import { A } from \"./a\";\nimport { B } from \"../../outside\";\nclass Root {}\n";
    try index.put(try engine.extractFacts(gpa, source, .ts, "src/root.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("definite match", violations[0].diagnostic.message);
}

test "fact rule: count supports every comparison operator" {
    const std = @import("std");
    const ProjectIndex = @import("engine").ProjectIndex;
    const fact_rule = @import("engine").fact_rule;
    const RuleSet = @import("engine").RuleSet;
    const initProjectEngine = @import("../tests/engine/project_dsl.zig").initProjectEngine;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = try initProjectEngine(&rule_set, "count-comparisons",
        \\rule count-comparisons {
        \\  kind project
        \\  match method @method
        \\  where { count class @class > 1 }
        \\  emit @method { message "gt" }
        \\}
        \\rule count-comparisons {
        \\  kind project
        \\  match method @method
        \\  where { count class @class >= 2 }
        \\  emit @method { message "ge" }
        \\}
        \\rule count-comparisons {
        \\  kind project
        \\  match method @method
        \\  where { count class @class < 3 }
        \\  emit @method { message "lt" }
        \\}
        \\rule count-comparisons {
        \\  kind project
        \\  match method @method
        \\  where { count class @class <= 2 }
        \\  emit @method { message "le" }
        \\}
        \\rule count-comparisons {
        \\  kind project
        \\  match method @method
        \\  where { count class @class == 2 }
        \\  emit @method { message "eq" }
        \\}
        \\rule count-comparisons {
        \\  kind project
        \\  match method @method
        \\  where { count class @class != 1 }
        \\  emit @method { message "ne" }
        \\}
    );
    defer engine.deinit();
    const rules = try engine.ensureCompiledFact();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, "package domain\ntype User struct{}\ntype Order struct{}\nfunc (u *User) Save() {}\n", .go, "domain/types.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const violations = try fact_rule.evaluate(arena_state.allocator(), rules, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 6), violations.len);
}
