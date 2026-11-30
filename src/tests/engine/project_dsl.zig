const dsl = @import("dsl");
const engine = @import("engine");

pub fn initProjectEngine(rules: *engine.RuleSet, id: []const u8, source: []const u8) !engine.Engine {
    try rules.upsertProject(.{ .id = id, .source = source }, .project);
    return engine.Engine.init(rules.allocator, rules, dsl.engine_compiler.ruleCompiler(), &.{});
}
