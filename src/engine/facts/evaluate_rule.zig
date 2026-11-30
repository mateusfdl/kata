const std = @import("std");

const compiled_rule = @import("compiled_rule.zig");
const context_query = @import("context_query.zig");
const diagnostic = @import("../diagnostic.zig");
const facts = @import("../facts.zig");
const fact_schema = @import("../fact_schema.zig");
const glob = @import("../glob.zig");
const message_rule = @import("message_rule.zig");
const predicate_query = @import("predicate_query.zig");
const project_rule = @import("../ProjectRule.zig");
const rule = @import("../rule.zig");

const ProjectIndex = @import("../ProjectIndex.zig").ProjectIndex;

const BoundFact = context_query.BoundFact;
const CompiledFactRule = compiled_rule.CompiledFactRule;
const Context = context_query.Context;
const Predicate = predicate_query.Predicate;
const Violation = project_rule.Violation;

const EvaluateFactSink = struct {
    out: *std.ArrayList(Violation),
    allocator: std.mem.Allocator,
    rule_value: CompiledFactRule,
    ctx: Context,
    bindings: []?BoundFact,

    pub fn visit(self: *EvaluateFactSink, file: *const facts.FileFacts, fact: fact_schema.Fact) std.mem.Allocator.Error!fact_schema.VisitControl {
        try evaluateFact(self.out, self.allocator, self.rule_value, self.ctx, self.bindings, .{ .fact = fact, .file = file });
        return .continue_scan;
    }
};

/// Evaluate fact rules against the index. `path_filter` restricts the output
/// to violations in that file while still using the whole index for
/// cross-file context (class names) - a violation is always attributed to the
/// file containing the fact, so other files never need per-fact evaluation.
pub fn evaluate(
    allocator: std.mem.Allocator,
    rules: []const CompiledFactRule,
    settings: []const rule.RuleSetting,
    index: *const ProjectIndex,
    path_filter: ?[]const u8,
) ![]Violation {
    var out: std.ArrayList(Violation) = .empty;
    errdefer out.deinit(allocator);

    try evaluateInto(allocator, rules, settings, index, path_filter, &out);

    std.mem.sort(Violation, out.items, {}, project_rule.violationLessThan);
    return out.toOwnedSlice(allocator);
}

pub fn evaluateInto(
    allocator: std.mem.Allocator,
    rules: []const CompiledFactRule,
    settings: []const rule.RuleSetting,
    index: *const ProjectIndex,
    path_filter: ?[]const u8,
    out: *std.ArrayList(Violation),
) !void {
    var class_names: std.StringHashMapUnmanaged(void) = .empty;
    defer class_names.deinit(allocator);
    if (needsClassIndex(rules)) try collectClassNames(allocator, index, &class_names);

    const ctx: Context = .{
        .allocator = allocator,
        .index = index,
        .class_names = &class_names,
    };

    if (path_filter) |path| {
        if (index.get(path)) |file| {
            for (rules) |r| try evaluateFile(out, allocator, r, settings, ctx, file);
        }
    } else {
        for (rules) |r| {
            var files = index.fileIterator();
            while (files.next()) |file| {
                try evaluateFile(out, allocator, r, settings, ctx, file);
            }
        }
    }
}

fn needsClassIndex(rules: []const CompiledFactRule) bool {
    for (rules) |compiled| {
        if (predicatesNeedClassIndex(compiled.predicates)) return true;
        for (compiled.message) |segment| {
            switch (segment) {
                .operand => |operand| if (operand.needsClassIndex()) return true,
                .literal => {},
            }
        }
    }

    return false;
}

fn predicatesNeedClassIndex(predicates: []const Predicate) bool {
    for (predicates) |predicate| {
        switch (predicate) {
            .scalar => |scalar| for (scalar.args) |operand| {
                if (operand.needsClassIndex()) return true;
            },
            .all_group, .any_group => |group| if (predicatesNeedClassIndex(group.members)) return true,
            .exists, .not_exists => |query| if (predicatesNeedClassIndex(query.predicates)) return true,
            .count => |count| if (predicatesNeedClassIndex(count.query.predicates)) return true,
        }
    }

    return false;
}

fn collectClassNames(
    allocator: std.mem.Allocator,
    index: *const ProjectIndex,
    class_names: *std.StringHashMapUnmanaged(void),
) !void {
    var files = index.fileIterator();
    while (files.next()) |file| {
        for (file.classes) |class_def| try class_names.put(allocator, class_def.name, {});
    }
}

fn evaluateFile(
    out: *std.ArrayList(Violation),
    allocator: std.mem.Allocator,
    r: CompiledFactRule,
    settings: []const rule.RuleSetting,
    ctx: Context,
    file: *const facts.FileFacts,
) !void {
    for (r.exclude_paths) |pattern| {
        if (glob.match(pattern, file.path)) return;
    }

    const policy = rule.resolvePolicy(settings, .project, r.id, file.path);
    if (!policy.enabled or policy.excluded) return;
    var configured = r;
    configured.severity = policy.severity orelse r.severity;

    const bindings = try ctx.allocator.alloc(?BoundFact, configured.capture_count);
    defer ctx.allocator.free(bindings);
    @memset(bindings, null);

    var sink: EvaluateFactSink = .{
        .out = out,
        .allocator = allocator,
        .rule_value = configured,
        .ctx = ctx,
        .bindings = bindings,
    };
    _ = try fact_schema.visitFacts(file, configured.fact, &sink);
}

fn evaluateFact(
    out: *std.ArrayList(Violation),
    allocator: std.mem.Allocator,
    r: CompiledFactRule,
    ctx: Context,
    bindings: []?BoundFact,
    root: BoundFact,
) !void {
    bindings[0] = root;
    if (try predicate_query.evaluate(r.predicates, ctx, bindings) != .yes) return;

    try out.append(allocator, .{
        .path = root.file.path,
        .diagnostic = .{
            .rule_id = r.id,
            .language = root.file.lang.toString(),
            .rule_scope = .project,
            .severity = r.severity,
            .message = try message_rule.render(allocator, r.message, ctx, bindings),
            .range = factRange(root.fact),
        },
    });
}

fn factRange(fact: fact_schema.Fact) diagnostic.Range {
    return switch (fact) {
        inline else => |f| f.range,
    };
}

test "fact rule: repository isolation flags service and top-level callers" {
    const project_fixture = @import("engine-test").project;
    const repository_isolation = @import("engine-test").fact_rules.repository_isolation;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.audit_repository_ts, .ts, "src/audit-repository.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.seed_script_ts, .ts, "scripts/seed.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 2), violations.len);
    try std.testing.expectEqualStrings("scripts/seed.ts", violations[0].path);
    try std.testing.expectEqualStrings("repository-isolation", violations[0].diagnostic.rule_id);
    try std.testing.expectEqualStrings("ts", violations[0].diagnostic.language);
    try std.testing.expectEqualStrings(
        "call to UserRepository.find is restricted to repository callers",
        violations[0].diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 3), violations[0].diagnostic.range.start.line);
    try std.testing.expectEqual(@as(u32, 2), violations[0].diagnostic.range.start.column);
    try std.testing.expectEqual(diagnostic.Severity.@"error", violations[0].diagnostic.severity);
    try std.testing.expectEqualStrings("src/order-service.ts", violations[1].path);
    try std.testing.expectEqualStrings(
        "call to UserRepository.find is restricted to repository callers",
        violations[1].diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 4), violations[1].diagnostic.range.start.line);
    try std.testing.expectEqual(@as(u32, 4), violations[1].diagnostic.range.start.column);
}

test "fact rule: path filter keeps cross-file context but reports one file" {
    const project_fixture = @import("engine-test").project;
    const repository_isolation = @import("engine-test").fact_rules.repository_isolation;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.seed_script_ts, .ts, "scripts/seed.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{repository_isolation}, &.{}, &index, "src/order-service.ts");

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/order-service.ts", violations[0].path);

    const missing = try evaluate(arena_state.allocator(), &.{repository_isolation}, &.{}, &index, "src/unknown.ts");
    try std.testing.expectEqual(@as(usize, 0), missing.len);
}

test "fact rule: ambiguous receivers emit nothing" {
    const project_fixture = @import("engine-test").project;
    const repository_isolation = @import("engine-test").fact_rules.repository_isolation;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const ambiguous_ts =
        "class OrderService {\n" ++
        "  handle(repo: UserRepository) {\n" ++
        "    repo.find(1);\n" ++
        "  }\n" ++
        "  other(repo: CacheClient) {\n" ++
        "    repo.get(1);\n" ++
        "  }\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, ambiguous_ts, .ts, "src/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "fact rule: receiver types not defined in the project emit nothing" {
    const repository_isolation = @import("engine-test").fact_rules.repository_isolation;
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const external_ts =
        "import { ExternalRepository } from \"some-lib\";\n" ++
        "class OrderService {\n" ++
        "  constructor(private repo: ExternalRepository) {}\n" ++
        "  create() {\n" ++
        "    this.repo.find(1);\n" ++
        "  }\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, external_ts, .ts, "src/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "fact rule: import boundary resolves relative specifiers" {
    const domain_no_infra = @import("engine-test").fact_rules.domain_no_infra;
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_user =
        "import { Db } from \"../infra/db\";\n" ++
        "import { Money } from \"./money\";\n" ++
        "export class User {}\n";
    const app_main =
        "import { Db } from \"../infra/db\";\n" ++
        "export const main = 1;\n";
    try index.put(try engine.extractFacts(gpa, domain_user, .ts, "src/domain/user.ts"));
    try index.put(try engine.extractFacts(gpa, app_main, .ts, "src/app/main.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{domain_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/domain/user.ts", violations[0].path);
    try std.testing.expectEqualStrings("domain-no-infra", violations[0].diagnostic.rule_id);
    try std.testing.expectEqualStrings(
        "import \"../infra/db\" is denied from the domain layer",
        violations[0].diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 0), violations[0].diagnostic.range.start.line);
}

test "fact rule: go import specifiers pass through verbatim" {
    const fact_rules = @import("engine-test").fact_rules;
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_order =
        "package domain\n" ++
        "import \"example.com/shop/infra/db\"\n" ++
        "var _ = db.Conn\n";
    try index.put(try engine.extractFacts(gpa, domain_order, .go, "internal/domain/order.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const boundary: CompiledFactRule = .{
        .id = "domain-no-infra",
        .fact = .import,
        .predicates = &.{
            fact_rules.scalar(.glob, &.{ fact_rules.rootField(.path), .{ .literal = "**/domain/**" } }),
            fact_rules.scalar(.glob, &.{ .{ .helper = .{ .id = .resolved_import_source, .capture = 0 } }, .{ .literal = "**/infra/**" } }),
        },
        .message = &.{.{ .literal = "infra import from domain" }},
    };
    const violations = try evaluate(arena_state.allocator(), &.{boundary}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("internal/domain/order.go", violations[0].path);
    try std.testing.expectEqualStrings("go", violations[0].diagnostic.language);
    try std.testing.expectEqual(@as(u32, 1), violations[0].diagnostic.range.start.line);
}

test "fact rule: zig import specifiers resolve relative to the importer" {
    const fact_rules = @import("engine-test").fact_rules;
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const source = "const db = @import(\"../infra/db.zig\");\n";
    try index.put(try engine.extractFacts(gpa, source, .zig, "src/domain/order.zig"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const boundary: CompiledFactRule = .{
        .id = "domain-no-infra",
        .fact = .import,
        .predicates = &.{
            fact_rules.scalar(.glob, &.{ fact_rules.rootField(.path), .{ .literal = "**/domain/**" } }),
            fact_rules.scalar(.glob, &.{ .{ .helper = .{ .id = .resolved_import_source, .capture = 0 } }, .{ .literal = "**/infra/**" } }),
        },
        .message = &.{.{ .literal = "infra import from domain" }},
    };
    const violations = try evaluate(arena_state.allocator(), &.{boundary}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/domain/order.zig", violations[0].path);
    try std.testing.expectEqualStrings("zig", violations[0].diagnostic.language);
    try std.testing.expectEqual(@as(u32, 0), violations[0].diagnostic.range.start.line);
}

test "fact rule: relative imports escaping the root emit nothing" {
    const domain_no_infra = @import("engine-test").fact_rules.domain_no_infra;
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_user =
        "import { Db } from \"../../../src/infra/db\";\n" ++
        "export class User {}\n";
    try index.put(try engine.extractFacts(gpa, domain_user, .ts, "src/domain/user.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{domain_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "fact rule: empty fields compare as empty strings" {
    const fact_rules = @import("engine-test").fact_rules;
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.seed_script_ts, .ts, "scripts/seed.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const top_level_calls: CompiledFactRule = .{
        .id = "top-level-calls",
        .fact = .call,
        .predicates = &.{
            fact_rules.scalar(.eq, &.{ fact_rules.rootField(.container), .{ .literal = "" } }),
        },
        .message = &.{.{ .literal = "top-level call" }},
    };
    const violations = try evaluate(arena_state.allocator(), &.{top_level_calls}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("scripts/seed.ts", violations[0].path);
    try std.testing.expectEqualStrings("top-level call", violations[0].diagnostic.message);
}

test "fact rule: class facts expose name and range" {
    const fact_rules = @import("engine-test").fact_rules;
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const repository_classes: CompiledFactRule = .{
        .id = "repository-classes",
        .fact = .class,
        .predicates = &.{
            fact_rules.scalar(.ends_with, &.{ fact_rules.rootField(.name), .{ .literal = "Repository" } }),
        },
        .message = &.{
            .{ .literal = "class " },
            .{ .operand = fact_rules.rootField(.name) },
            .{ .literal = " is a repository" },
        },
    };
    const violations = try evaluate(arena_state.allocator(), &.{repository_classes}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/user-repository.ts", violations[0].path);
    try std.testing.expectEqualStrings("class UserRepository is a repository", violations[0].diagnostic.message);
    try std.testing.expectEqual(@as(u32, 0), violations[0].diagnostic.range.start.line);
    try std.testing.expectEqual(@as(u32, 7), violations[0].diagnostic.range.start.column);
}

test "fact rule: regex and any-of predicates filter facts" {
    const fact_rules = @import("engine-test").fact_rules;
    const project_fixture = @import("engine-test").project;
    const mvzr = @import("mvzr");
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.audit_repository_ts, .ts, "src/audit-repository.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const finders: CompiledFactRule = .{
        .id = "finders",
        .fact = .call,
        .predicates = &.{
            .{ .scalar = .{
                .op = .match,
                .args = &.{fact_rules.rootField(.method)},
                .regex = mvzr.compile("^find").?,
            } },
            fact_rules.scalar(.any_of, &.{
                fact_rules.rootField(.container),
                .{ .literal = "OrderService" },
                .{ .literal = "BillingService" },
            }),
        },
        .message = &.{.{ .literal = "finder call" }},
    };
    const violations = try evaluate(arena_state.allocator(), &.{finders}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/order-service.ts", violations[0].path);
}

test "fact rule: missing message operands render as question marks" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const untyped_ts =
        "function run(client) {\n" ++
        "  client.send(1);\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, untyped_ts, .ts, "src/run.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const all_calls: CompiledFactRule = .{
        .id = "all-calls",
        .fact = .call,
        .predicates = &.{},
        .message = &.{
            .{ .literal = "receiver type is " },
            .{ .operand = .{ .helper = .{ .id = .receiver_type, .capture = 0 } } },
        },
        .severity = .warn,
    };
    const violations = try evaluate(arena_state.allocator(), &.{all_calls}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("receiver type is ?", violations[0].diagnostic.message);
    try std.testing.expectEqual(diagnostic.Severity.warn, violations[0].diagnostic.severity);
}

test "fact rule: exclude paths skip matching files" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/generated/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const all_calls: CompiledFactRule = .{
        .id = "all-calls",
        .fact = .call,
        .predicates = &.{},
        .message = &.{.{ .literal = "call" }},
        .exclude_paths = &.{"src/generated/**"},
    };
    const violations = try evaluate(arena_state.allocator(), &.{all_calls}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/order-service.ts", violations[0].path);
}

test "fact rule: setting exclude glob suppresses violations for matching files" {
    const project_fixture = @import("engine-test").project;
    const repository_isolation = @import("engine-test").fact_rules.repository_isolation;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const excluding = [_]rule.RuleSetting{.{ .lang = null, .id = "repository-isolation", .project = true, .exclude = &.{"src/order-*.ts"} }};
    const violations = try evaluate(arena_state.allocator(), &.{repository_isolation}, &excluding, &index, null);
    try std.testing.expectEqual(@as(usize, 0), violations.len);

    const other_glob = [_]rule.RuleSetting{.{ .lang = null, .id = "repository-isolation", .project = true, .exclude = &.{"test/**"} }};
    const kept = try evaluate(arena_state.allocator(), &.{repository_isolation}, &other_glob, &index, null);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
}

test "fact rule: config severity overrides violation severity" {
    const project_fixture = @import("engine-test").project;
    const repository_isolation = @import("engine-test").fact_rules.repository_isolation;
    const RuleSet = @import("../RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, project_fixture.order_service_ts, .ts, "src/order-service.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const demoting = [_]rule.RuleSetting{.{ .lang = null, .id = "repository-isolation", .project = true, .severity = .warn }};
    const demoted = try evaluate(arena_state.allocator(), &.{repository_isolation}, &demoting, &index, null);
    try std.testing.expectEqual(@as(usize, 1), demoted.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, demoted[0].diagnostic.severity);

    const without_severity = [_]rule.RuleSetting{.{ .lang = null, .id = "repository-isolation", .project = true }};
    const default_severity = try evaluate(arena_state.allocator(), &.{repository_isolation}, &without_severity, &index, null);
    try std.testing.expectEqual(diagnostic.Severity.@"error", default_severity[0].diagnostic.severity);

    const lang_scoped = [_]rule.RuleSetting{.{ .lang = .ts, .id = "repository-isolation", .severity = .warn }};
    const untouched = try evaluate(arena_state.allocator(), &.{repository_isolation}, &lang_scoped, &index, null);
    try std.testing.expectEqual(diagnostic.Severity.@"error", untouched[0].diagnostic.severity);
}
