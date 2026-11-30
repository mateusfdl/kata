const std = @import("std");

const diagnostic = @import("diagnostic.zig");
const facts = @import("facts.zig");
const glob = @import("glob.zig");
const language = @import("language.zig");
const rule = @import("rule.zig");

const ProjectIndex = @import("ProjectIndex.zig").ProjectIndex;

pub const ProjectRule = struct {
    id: []const u8,
    kind: Kind,

    pub const RestrictedCallers = struct {
        callee_suffix: []const u8,
        caller_suffix: []const u8,
    };

    pub const ImportBoundary = struct {
        from: []const u8,
        deny: []const u8,
    };

    pub const Kind = union(enum) {
        restricted_callers: RestrictedCallers,
        import_boundary: ImportBoundary,

        pub const Tag = std.meta.Tag(Kind);

        pub fn tagFromString(s: []const u8) ?Tag {
            if (std.mem.eql(u8, s, "restricted-callers")) return .restricted_callers;
            if (std.mem.eql(u8, s, "import-boundary")) return .import_boundary;
            return null;
        }
    };
};

pub const Violation = struct {
    path: []const u8,
    diagnostic: diagnostic.Diagnostic,
};

/// evaluate project rules against the index. `path_filter` restricts the
/// output to violations in that file while still using the whole index for
/// cross-file context (callee types), violations are always attributed to
/// the file containing the offending call or import.
pub fn evaluate(
    allocator: std.mem.Allocator,
    rules: []const ProjectRule,
    settings: []const rule.RuleSetting,
    index: *const ProjectIndex,
    path_filter: ?[]const u8,
) ![]Violation {
    var out: std.ArrayList(Violation) = .empty;
    errdefer out.deinit(allocator);

    try evaluateInto(allocator, rules, settings, index, path_filter, &out);

    std.mem.sort(Violation, out.items, {}, violationLessThan);
    return out.toOwnedSlice(allocator);
}

pub fn evaluateInto(
    allocator: std.mem.Allocator,
    rules: []const ProjectRule,
    settings: []const rule.RuleSetting,
    index: *const ProjectIndex,
    path_filter: ?[]const u8,
    out: *std.ArrayList(Violation),
) !void {
    const start = out.items.len;

    for (rules) |project| {
        switch (project.kind) {
            .restricted_callers => |rc| try evaluateRestrictedCallers(allocator, project.id, rc, index, path_filter, out),
            .import_boundary => |ib| try evaluateImportBoundary(allocator, project.id, ib, index, path_filter, out),
        }
    }

    var i: usize = start;
    while (i < out.items.len) {
        const policy = rule.resolvePolicy(settings, .project, out.items[i].diagnostic.rule_id, out.items[i].path);
        if (!policy.enabled or policy.excluded) {
            _ = out.swapRemove(i);
        } else {
            if (policy.severity) |severity| out.items[i].diagnostic.severity = severity;
            i += 1;
        }
    }
}

fn evaluateRestrictedCallers(
    allocator: std.mem.Allocator,
    rule_id: []const u8,
    restricted: ProjectRule.RestrictedCallers,
    index: *const ProjectIndex,
    path_filter: ?[]const u8,
    out: *std.ArrayList(Violation),
) !void {
    var callee_types: std.StringHashMapUnmanaged(void) = .empty;
    defer callee_types.deinit(allocator);

    var defs = index.fileIterator();
    while (defs.next()) |file| {
        for (file.classes) |class_def| {
            if (!std.mem.endsWith(u8, class_def.name, restricted.callee_suffix)) continue;
            try callee_types.put(allocator, class_def.name, {});
        }
    }

    if (path_filter) |path| {
        const file = index.get(path) orelse return;

        try restrictedCallsInFile(allocator, rule_id, restricted, file, &callee_types, out);

        return;
    }

    var callers = index.fileIterator();
    while (callers.next()) |file| {
        try restrictedCallsInFile(allocator, rule_id, restricted, file, &callee_types, out);
    }
}

fn restrictedCallsInFile(
    allocator: std.mem.Allocator,
    rule_id: []const u8,
    restricted: ProjectRule.RestrictedCallers,
    file: *const facts.FileFacts,
    callee_types: *const std.StringHashMapUnmanaged(void),
    out: *std.ArrayList(Violation),
) !void {
    for (file.calls) |call| {
        if (call.receiver.len == 0) continue;
        const receiver_type = facts.receiverType(file, call.receiver) orelse continue;
        if (!std.mem.endsWith(u8, receiver_type, restricted.callee_suffix)) continue;
        if (!callee_types.contains(receiver_type)) continue;
        if (call.container.len > 0 and std.mem.endsWith(u8, call.container, restricted.caller_suffix)) continue;

        try out.append(allocator, .{
            .path = file.path,
            .diagnostic = .{
                .rule_id = rule_id,
                .language = file.lang.toString(),
                .rule_scope = .project,
                .message = try std.fmt.allocPrint(
                    allocator,
                    "call to {s}.{s} is restricted to *{s} callers",
                    .{ receiver_type, call.method, restricted.caller_suffix },
                ),
                .range = call.range,
            },
        });
    }
}

fn evaluateImportBoundary(
    allocator: std.mem.Allocator,
    rule_id: []const u8,
    boundary: ProjectRule.ImportBoundary,
    index: *const ProjectIndex,
    path_filter: ?[]const u8,
    out: *std.ArrayList(Violation),
) !void {
    if (path_filter) |path| {
        const file = index.get(path) orelse return;
        try importBoundaryInFile(allocator, rule_id, boundary, file, out);

        return;
    }

    var files = index.fileIterator();
    while (files.next()) |file| {
        try importBoundaryInFile(allocator, rule_id, boundary, file, out);
    }
}

fn importBoundaryInFile(
    allocator: std.mem.Allocator,
    rule_id: []const u8,
    boundary: ProjectRule.ImportBoundary,
    file: *const facts.FileFacts,
    out: *std.ArrayList(Violation),
) !void {
    if (!glob.match(boundary.from, file.path)) return;
    for (file.imports) |im| {
        if (!try importDenied(allocator, boundary.deny, file.path, file.lang, im.source)) continue;

        try out.append(allocator, .{
            .path = file.path,
            .diagnostic = .{
                .rule_id = rule_id,
                .language = file.lang.toString(),
                .rule_scope = .project,
                .message = try std.fmt.allocPrint(
                    allocator,
                    "import \"{s}\" is denied from {s}",
                    .{ im.source, boundary.from },
                ),
                .range = im.range,
            },
        });
    }
}

fn importDenied(
    allocator: std.mem.Allocator,
    deny: []const u8,
    importer_path: []const u8,
    lang: language.Name,
    specifier: []const u8,
) !bool {
    const resolved = (try facts.resolveImportSource(allocator, lang.family(), importer_path, specifier)) orelse return false;

    return glob.match(deny, resolved);
}

pub fn violationLessThan(_: void, a: Violation, b: Violation) bool {
    switch (std.mem.order(u8, a.path, b.path)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }

    return diagnostic.lessThan({}, a.diagnostic, b.diagnostic);
}

test "project rule: restricted-callers flags non-repository callers only" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try project_fixture.indexTsFiles(&engine, gpa, &index);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    const v = violations[0];
    try std.testing.expectEqualStrings("src/order-service.ts", v.path);
    try std.testing.expectEqualStrings("repository-isolation", v.diagnostic.rule_id);
    try std.testing.expectEqualStrings("ts", v.diagnostic.language);
    try std.testing.expectEqualStrings(
        "call to UserRepository.find is restricted to *Repository callers",
        v.diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 4), v.diagnostic.range.start.line);
    try std.testing.expectEqual(@as(u32, 4), v.diagnostic.range.start.column);
}

test "project rule: path filter keeps cross-file context but reports one file" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try project_fixture.indexTsFiles(&engine, gpa, &index);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const filtered = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, "src/order-service.ts");
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqualStrings("src/order-service.ts", filtered[0].path);

    const clean = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, "src/audit-repository.ts");
    try std.testing.expectEqual(@as(usize, 0), clean.len);
}

test "project rule: setting exclude glob suppresses violations for matching files" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try project_fixture.indexTsFiles(&engine, gpa, &index);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const excluding = [_]rule.RuleSetting{.{ .lang = null, .id = "repository-isolation", .project = true, .exclude = &.{"src/order-*.ts"} }};
    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &excluding, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "project rule: config severity demotes violations to warn severity" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();
    try project_fixture.indexTsFiles(&engine, gpa, &index);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const settings = [_]rule.RuleSetting{.{ .lang = null, .id = "repository-isolation", .project = true, .severity = .warn }};
    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &settings, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqual(diagnostic.Severity.warn, violations[0].diagnostic.severity);
}

test "project rule: go constructor channel resolves receivers" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const repository_go =
        "package repo\n" ++
        "type UserRepository struct{}\n" ++
        "func (r *UserRepository) Find(id int) {}\n";
    const service_go =
        "package service\n" ++
        "type OrderService struct{}\n" ++
        "func (s *OrderService) Create() {\n" ++
        "\tr := NewUserRepository()\n" ++
        "\tr.Find(1)\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, repository_go, .go, "internal/repo/user.go"));
    try index.put(try engine.extractFacts(gpa, service_go, .go, "internal/service/order.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("internal/service/order.go", violations[0].path);
    try std.testing.expectEqualStrings(
        "call to UserRepository.Find is restricted to *Repository callers",
        violations[0].diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 4), violations[0].diagnostic.range.start.line);
}

test "project rule: zig constructor channel resolves receivers" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const repository_zig =
        "const UserRepository = struct {\n" ++
        "    pub fn find(self: *UserRepository, id: u32) void {\n" ++
        "        _ = self;\n" ++
        "        _ = id;\n" ++
        "    }\n" ++
        "};\n";
    const service_zig =
        "const UserRepository = @import(\"../repo/user.zig\").UserRepository;\n" ++
        "const OrderService = struct {\n" ++
        "    pub fn create(self: *OrderService) void {\n" ++
        "        _ = self;\n" ++
        "        const r = UserRepository{};\n" ++
        "        r.find(1);\n" ++
        "    }\n" ++
        "};\n";
    try index.put(try engine.extractFacts(gpa, repository_zig, .zig, "src/repo/user.zig"));
    try index.put(try engine.extractFacts(gpa, service_zig, .zig, "src/service/order.zig"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/service/order.zig", violations[0].path);
    try std.testing.expectEqualStrings(
        "call to UserRepository.find is restricted to *Repository callers",
        violations[0].diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 5), violations[0].diagnostic.range.start.line);
}

test "project rule: top-level callers are not repositories" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const script_ts =
        "import { UserRepository } from \"./user-repository\";\n" ++
        "const repo: UserRepository = makeRepo();\n" ++
        "function seed() {\n" ++
        "  repo.find(1);\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, script_ts, .ts, "scripts/seed.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("scripts/seed.ts", violations[0].path);
}

test "project rule: ambiguous receivers are skipped" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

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

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "project rule: callee types not defined in the project are skipped" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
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

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "project rule: violations are sorted by path and position" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const caller_template =
        "import { UserRepository } from \"./user-repository\";\n" ++
        "class Caller {\n" ++
        "  constructor(private repo: UserRepository) {}\n" ++
        "  go() {\n" ++
        "    this.repo.find(1);\n" ++
        "  }\n" ++
        "}\n";
    try index.put(try engine.extractFacts(gpa, project_fixture.user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, caller_template, .ts, "src/zz-caller.ts"));
    try index.put(try engine.extractFacts(gpa, caller_template, .ts, "src/aa-caller.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.repository_isolation}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 2), violations.len);
    try std.testing.expectEqualStrings("src/aa-caller.ts", violations[0].path);
    try std.testing.expectEqualStrings("src/zz-caller.ts", violations[1].path);
}

test "project rule: import-boundary resolves ts relative specifiers" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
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

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.domain_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    const v = violations[0];
    try std.testing.expectEqualStrings("src/domain/user.ts", v.path);
    try std.testing.expectEqualStrings("domain-no-infra", v.diagnostic.rule_id);
    try std.testing.expectEqualStrings("ts", v.diagnostic.language);
    try std.testing.expectEqualStrings(
        "import \"../infra/db\" is denied from src/domain/**",
        v.diagnostic.message,
    );
    try std.testing.expectEqual(@as(u32, 0), v.diagnostic.range.start.line);
}

test "project rule: import-boundary resolves zig imports without a dot prefix" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const app_no_infra: ProjectRule = .{
        .id = "app-no-infra",
        .kind = .{ .import_boundary = .{
            .from = "src/**",
            .deny = "src/infra/**",
        } },
    };

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const app = "const db = @import(\"infra/db.zig\");\nconst std = @import(\"std\");\n";
    const infra_db = "pub const Conn = struct {};\n";
    try index.put(try engine.extractFacts(gpa, app, .zig, "src/app.zig"));
    try index.put(try engine.extractFacts(gpa, infra_db, .zig, "src/infra/db.zig"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{app_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/app.zig", violations[0].path);
    try std.testing.expectEqual(@as(u32, 0), violations[0].diagnostic.range.start.line);
}

test "project rule: import-boundary resolves zig relative imports" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_order = "const db = @import(\"../infra/db.zig\");\nconst Conn = db.Conn;\n";
    const infra_db = "pub const Conn = struct {};\n";
    try index.put(try engine.extractFacts(gpa, domain_order, .zig, "src/domain/order.zig"));
    try index.put(try engine.extractFacts(gpa, infra_db, .zig, "src/infra/db.zig"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.domain_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("src/domain/order.zig", violations[0].path);
    try std.testing.expectEqual(@as(u32, 0), violations[0].diagnostic.range.start.line);
}

test "project rule: import-boundary matches go import strings" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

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
    const infra_db =
        "package db\n" ++
        "import \"example.com/shop/domain\"\n" ++
        "var Conn = 1\n";
    try index.put(try engine.extractFacts(gpa, domain_order, .go, "internal/domain/order.go"));
    try index.put(try engine.extractFacts(gpa, infra_db, .go, "internal/infra/db/db.go"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const boundary: ProjectRule = .{
        .id = "domain-no-infra",
        .kind = .{ .import_boundary = .{
            .from = "**/domain/**",
            .deny = "**/infra/**",
        } },
    };
    const violations = try evaluate(arena_state.allocator(), &.{boundary}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 1), violations.len);
    try std.testing.expectEqualStrings("internal/domain/order.go", violations[0].path);
    try std.testing.expectEqual(@as(u32, 1), violations[0].diagnostic.range.start.line);
}

test "project rule: import-boundary never denies relative imports escaping the root" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_user =
        "import { Db } from \"../../../src/infra/db\";\n" ++
        "export class User {}\n";
    try index.put(try engine.extractFacts(gpa, domain_user, .ts, "src/domain/user.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.domain_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "project rule: import-boundary judges relative imports by resolved path only" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_user =
        "import { Db } from \"../infra/../shared/db\";\n" ++
        "export class User {}\n";
    try index.put(try engine.extractFacts(gpa, domain_user, .ts, "src/domain/user.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const boundary: ProjectRule = .{
        .id = "domain-no-infra",
        .kind = .{ .import_boundary = .{
            .from = "src/domain/**",
            .deny = "**/infra/**",
        } },
    };
    const violations = try evaluate(arena_state.allocator(), &.{boundary}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}

test "project rule: import-boundary ignores imports outside the deny glob" {
    const project_fixture = @import("engine-test").project;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = project_fixture.initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    const domain_user =
        "import { Money } from \"./money\";\n" ++
        "import { uuid } from \"uuid\";\n" ++
        "export class User {}\n";
    try index.put(try engine.extractFacts(gpa, domain_user, .ts, "src/domain/user.ts"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const violations = try evaluate(arena_state.allocator(), &.{project_fixture.domain_no_infra}, &.{}, &index, null);

    try std.testing.expectEqual(@as(usize, 0), violations.len);
}
