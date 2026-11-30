const std = @import("std");

const ast = @import("../../dsl/ast.zig");
const compiler = @import("../../dsl/compile.zig");
const engine = @import("engine");
const fact_compile = @import("../../dsl/fact_compile.zig");
const lower = @import("../../dsl/lower.zig");
const parser = @import("../../dsl/parser.zig");
const tokenizer = @import("../../dsl/tokenizer.zig");

pub fn parse(allocator: std.mem.Allocator, source: []const u8, diag: *parser.Diagnostic) !ast.File {
    var p = try parser.Parser.init(allocator, source, diag);
    return p.parseFile();
}

pub fn parseRuleFile(arena: std.mem.Allocator, source: []const u8) !ast.File {
    var diag: parser.Diagnostic = .{};
    return parse(arena, source, &diag);
}

pub fn compileLocal(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    lang: engine.language.Name,
    source: []const u8,
) !engine.rule.CompiledRule {
    const file = try parseRuleFile(arena, source);
    var diag: engine.rule.Diagnostic = .{};
    return compiler.compile(gpa, lang, file, &diag);
}

pub fn compileProject(arena: std.mem.Allocator, source: []const u8) ![]engine.fact_rule.CompiledFactRule {
    const file = try parseRuleFile(arena, source);
    var diag: engine.rule.Diagnostic = .{};
    return fact_compile.compile(arena, file, &diag);
}

pub fn matchPattern(arena: std.mem.Allocator, source: []const u8) !ast.NodePattern {
    const file = try parseRuleFile(arena, source);
    return file.rules[0].match.?.node;
}

pub fn lowerPattern(arena: std.mem.Allocator, source: []const u8) !lower.Lowered {
    const pattern = try matchPattern(arena, source);
    var lowerer = lower.Lowerer.init(arena, engine.family.of(.ts_family));
    return lowerer.finish(try lowerer.lowerPattern(pattern));
}

pub fn collectKinds(arena: std.mem.Allocator, source: []const u8) ![]const tokenizer.TokenKind {
    var diag: tokenizer.Diagnostic = .{};
    var tokens = tokenizer.Tokenizer.init(source, &diag);
    var kinds: std.ArrayList(tokenizer.TokenKind) = .empty;
    while (true) {
        const token = try tokens.next();
        try kinds.append(arena, token.kind);
        if (token.kind == .eof) break;
    }
    return kinds.toOwnedSlice(arena);
}
