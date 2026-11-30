const std = @import("std");

const Engine = @import("../../engine/Engine.zig").Engine;
const language = @import("../../engine/language.zig");
const ProjectIndex = @import("../../engine/ProjectIndex.zig").ProjectIndex;
const ProjectRule = @import("../../engine/ProjectRule.zig").ProjectRule;
const rule = @import("../../engine/rule.zig");
const rule_compiler = @import("../../engine/rule_compiler.zig");
const RuleSet = @import("../../engine/RuleSet.zig").RuleSet;

const compileNoFacts = @import("compiler.zig").compileNoFacts;

pub fn initEngine(rules: *RuleSet, settings: []const rule.RuleSetting) Engine {
    return Engine.init(rules.allocator, rules, .{ .compileLang = noLanguageRules, .compileFacts = compileNoFacts }, settings);
}

fn noLanguageRules(_: std.mem.Allocator, _: language.Name, _: []const rule.RawRule, _: *rule.Diagnostic) rule_compiler.CompileError!?rule.CompiledRule {
    return null;
}

pub fn indexTsFiles(engine: *Engine, gpa: std.mem.Allocator, index: *ProjectIndex) !void {
    try index.put(try engine.extractFacts(gpa, user_repository_ts, .ts, "src/user-repository.ts"));
    try index.put(try engine.extractFacts(gpa, order_service_ts, .ts, "src/order-service.ts"));
    try index.put(try engine.extractFacts(gpa, audit_repository_ts, .ts, "src/audit-repository.ts"));
}

pub const user_repository_ts = @embedFile("projects/user-repository.ts");
pub const order_service_ts = @embedFile("projects/order-service.ts");
pub const audit_repository_ts = @embedFile("projects/audit-repository.ts");
pub const seed_script_ts = @embedFile("projects/seed-script.ts");

pub const repository_isolation: ProjectRule = .{
    .id = "repository-isolation",
    .kind = .{ .restricted_callers = .{
        .callee_suffix = "Repository",
        .caller_suffix = "Repository",
    } },
};

pub const domain_no_infra: ProjectRule = .{
    .id = "domain-no-infra",
    .kind = .{ .import_boundary = .{
        .from = "src/domain/**",
        .deny = "src/infra/**",
    } },
};
