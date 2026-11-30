const std = @import("std");

const fact_rule = @import("../../engine/fact_rule.zig");
const language = @import("../../engine/language.zig");
const rule = @import("../../engine/rule.zig");
const rule_compiler = @import("../../engine/rule_compiler.zig");

pub const FakeCompiler = struct {
    const Mode = enum { none, fail, oom };

    pub threadlocal var calls: std.EnumArray(language.Name, u32) = .initFill(0);
    pub threadlocal var mode: Mode = .none;

    pub fn init(initial_mode: Mode) rule_compiler.RuleCompiler {
        calls = .initFill(0);
        mode = initial_mode;
        return .{ .compileLang = compileLang, .compileFacts = compileNoFacts };
    }

    fn compileLang(
        _: std.mem.Allocator,
        lang: language.Name,
        _: []const rule.RawRule,
        diagnostic: *rule.Diagnostic,
    ) rule_compiler.CompileError!?rule.CompiledRule {
        calls.getPtr(lang).* += 1;
        switch (mode) {
            .none => return null,
            .fail => {
                diagnostic.* = .{ .lang = lang, .rule_id = "boom-rule", .detail = "boom" };
                return error.CompileFailed;
            },
            .oom => return error.OutOfMemory,
        }
    }
};

pub fn compileNoFacts(
    _: std.mem.Allocator,
    _: std.mem.Allocator,
    _: []const rule.RawRule,
    _: *rule.Diagnostic,
) rule_compiler.CompileError![]const fact_rule.CompiledFactRule {
    return &.{};
}
