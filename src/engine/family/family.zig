const std = @import("std");
const ts = @import("tree_sitter");

const node_kinds = @import("node_kinds");

const containing_interval = @import("shared").containing_interval;
const diagnostic = @import("../diagnostic.zig");
const facts = @import("../facts.zig");
const interval = @import("shared").interval;
const metric = @import("../metric.zig");
const query = @import("../query.zig");
const Node = @import("../node.zig").Node;

const ByteInterval = interval.Type(u32, .half_open);
const ClassSelector = containing_interval.Selector(facts.ClassDef, ByteInterval, classInterval);

pub const Family = enum {
    ts_family,
    go,
    zig,
};

pub fn of(fam: Family) *const Adapter {
    return switch (fam) {
        .ts_family => &@import("ts_family.zig").adapter,
        .go => &@import("go.zig").adapter,
        .zig => &@import("zig.zig").adapter,
    };
}

pub const Adapter = struct {
    supertypes: []const node_kinds.Supertype,
    kind_count: u16,
    kindName: *const fn (id: u16) []const u8,
    kindId: *const fn (name: []const u8, named: bool) u16,
    fieldId: *const fn (name: []const u8) u16,
    fieldName: *const fn (id: u16) ?[]const u8,
    buildKindRemap: *const fn (grammar: *const ts.Language, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u16,
    buildFieldRemap: *const fn (grammar: *const ts.Language, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u16,
    buildMetricTable: *const fn (gpa: std.mem.Allocator) std.mem.Allocator.Error![]?metric.MetricKind,
    logical_operators: []const []const u8,
    contextKind: *const fn (id: u16) ?diagnostic.ContextKind,
    contextName: *const fn (allocator: std.mem.Allocator, node: Node, source: []const u8) std.mem.Allocator.Error![]const u8,
    extraContext: ?*const fn (allocator: std.mem.Allocator, node: Node, kind: diagnostic.ContextKind, source: []const u8) std.mem.Allocator.Error!?diagnostic.Context,
    paramCount: *const fn (node: Node) ?u32,
    argCount: *const fn (node: Node) ?u32,
    fact_patterns: []const query.Pattern,
    resolveContainers: *const fn (classes: []const facts.ClassDef, methods: []facts.MethodDef, calls: []facts.Call) void,
    constructor_prefix: ?[]const u8,
    isRelativeImport: *const fn (specifier: []const u8) bool,
};

pub fn neverRelativeImport(specifier: []const u8) bool {
    _ = specifier;
    return false;
}

pub fn resolveContainersByEnclosingClass(classes: []const facts.ClassDef, methods: []facts.MethodDef, calls: []facts.Call) void {
    for (methods) |*method| {
        if (method.container.len == 0) method.container = innermostClassName(classes, method.start, method.end) orelse "";
    }

    for (calls) |*call| {
        std.debug.assert(call.start < std.math.maxInt(u32));
        call.container = innermostClassName(classes, call.start, call.start + 1) orelse "";
    }
}

fn innermostClassName(classes: []const facts.ClassDef, start: u32, end: u32) ?[]const u8 {
    const index = ClassSelector.innermost(classes, .init(start, end)) orelse return null;
    return classes[index].name;
}

fn classInterval(class: facts.ClassDef) ByteInterval {
    return .init(class.start, class.end);
}

pub fn nameFromField(allocator: std.mem.Allocator, node: Node, source: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const name = node.childByFieldName("name") orelse return null;
    const text = name.text(source) orelse return null;

    return try allocator.dupe(u8, text);
}

pub fn nameFromFirstNamedChild(allocator: std.mem.Allocator, node: Node, source: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const first_child = node.namedChild(0) orelse return null;

    return nameFromField(allocator, first_child, source);
}

/// indexed by kata kind id: the enum field value is the id, so the table is a
/// pure compile-time projection of the classifier over the family's named kinds
/// the anonymous range stays null (no metric is an anonymous token).
pub fn MetricTable(
    comptime Kind: type,
    comptime size: u16,
    comptime classifyKind: fn (Kind) ?metric.MetricKind,
) type {
    return struct {
        pub fn build(gpa: std.mem.Allocator) std.mem.Allocator.Error![]?metric.MetricKind {
            const table = try gpa.alloc(?metric.MetricKind, size);
            @memset(table, null);

            inline for (@typeInfo(Kind).@"enum".fields) |f| {
                if (f.value != 0) {
                    if (classifyKind(@enumFromInt(f.value))) |mk| table[f.value] = mk;
                }
            }

            return table;
        }
    };
}

pub fn PatternFns(comptime Kind: type, comptime Field: type) type {
    return struct {
        pub fn sym(comptime name: []const u8) u16 {
            return @intFromEnum(@field(Kind, name));
        }

        pub fn fld(comptime field_: Field) u16 {
            return @intFromEnum(field_);
        }

        pub fn pat(comptime name: []const u8) query.Pattern {
            return .{ .kind = .{ .symbol = sym(name) } };
        }

        pub fn patC(comptime name: []const u8, capture: query.CaptureId) query.Pattern {
            return .{ .kind = .{ .symbol = sym(name) }, .capture = capture };
        }

        pub fn patF(comptime name: []const u8, comptime fields: []const query.Field) query.Pattern {
            return .{ .kind = .{ .symbol = sym(name) }, .fields = fields };
        }

        pub fn patCF(comptime name: []const u8, capture: query.CaptureId, comptime fields: []const query.Field) query.Pattern {
            return .{ .kind = .{ .symbol = sym(name) }, .capture = capture, .fields = fields };
        }

        pub fn field(comptime name: Field, pattern: query.Pattern) query.Field {
            return .{ .relation = .{ .field = fld(name) }, .pattern = pattern };
        }

        pub fn child(pattern: query.Pattern) query.Field {
            return .{ .relation = .child, .pattern = pattern };
        }

        pub fn first(pattern: query.Pattern) query.Field {
            return .{ .relation = .first_child, .pattern = pattern };
        }

        pub fn either(comptime branches: []const query.Pattern) query.Pattern {
            return .{ .kind = .{ .alternation = branches } };
        }

        pub fn eitherC(comptime branches: []const query.Pattern, capture: query.CaptureId) query.Pattern {
            return .{ .kind = .{ .alternation = branches }, .capture = capture };
        }
    };
}

pub fn KindFns(
    comptime Kind: type,
    comptime anon_names: []const []const u8,
    comptime anon_base: u16,
) type {
    return struct {
        pub fn id(name: []const u8, named: bool) u16 {
            if (named) {
                return if (std.meta.stringToEnum(Kind, name)) |k| @intFromEnum(k) else 0;
            }
            for (anon_names, 0..) |token, i| {
                if (std.mem.eql(u8, token, name)) return anon_base + @as(u16, @intCast(i));
            }
            return 0;
        }
    };
}

pub fn FieldFns(comptime Field: type) type {
    return struct {
        pub fn id(field_name: []const u8) u16 {
            return if (std.meta.stringToEnum(Field, field_name)) |f| @intFromEnum(f) else 0;
        }

        pub fn name(field_id: u16) ?[]const u8 {
            if (field_id == 0) return null;
            return @tagName(@as(Field, @enumFromInt(field_id)));
        }
    };
}

test "engine: family adapters classify enclosing context kinds" {
    const Case = struct {
        family: Family,
        kind_name: []const u8,
        context_kind: diagnostic.ContextKind,
    };
    const cases = [_]Case{
        .{ .family = .ts_family, .kind_name = "function_declaration", .context_kind = .function },
        .{ .family = .ts_family, .kind_name = "function_expression", .context_kind = .function },
        .{ .family = .ts_family, .kind_name = "generator_function_declaration", .context_kind = .function },
        .{ .family = .ts_family, .kind_name = "generator_function", .context_kind = .function },
        .{ .family = .ts_family, .kind_name = "arrow_function", .context_kind = .function },
        .{ .family = .ts_family, .kind_name = "method_definition", .context_kind = .method },
        .{ .family = .ts_family, .kind_name = "class_declaration", .context_kind = .class },
        .{ .family = .ts_family, .kind_name = "abstract_class_declaration", .context_kind = .class },
        .{ .family = .ts_family, .kind_name = "interface_declaration", .context_kind = .class },
        .{ .family = .ts_family, .kind_name = "internal_module", .context_kind = .namespace },
        .{ .family = .ts_family, .kind_name = "module", .context_kind = .namespace },
        .{ .family = .go, .kind_name = "function_declaration", .context_kind = .function },
        .{ .family = .go, .kind_name = "method_declaration", .context_kind = .method },
        .{ .family = .go, .kind_name = "type_declaration", .context_kind = .class },
    };

    for (cases) |case| {
        const adapter = of(case.family);
        const kind_id = adapter.kindId(case.kind_name, true);

        try std.testing.expectEqual(case.context_kind, adapter.contextKind(kind_id).?);
    }

    for ([_]Family{ .ts_family, .go }) |family_name| {
        const adapter = of(family_name);
        const kind_id = adapter.kindId("if_statement", true);

        try std.testing.expectEqual(@as(?diagnostic.ContextKind, null), adapter.contextKind(kind_id));
    }
}

test "engine: family adapters expose the dense kind count" {
    try std.testing.expectEqual(node_kinds.ts_family.kind_count, of(.ts_family).kind_count);
    try std.testing.expectEqual(node_kinds.go.kind_count, of(.go).kind_count);
    try std.testing.expectEqual(
        of(.ts_family).kindId("call_expression", true) < of(.ts_family).kind_count,
        true,
    );
    try std.testing.expectEqual(
        of(.go).kindId("call_expression", true) < of(.go).kind_count,
        true,
    );
}

test "family: adapters expose exact logical operator lists" {
    const ts_expected = [_][]const u8{ "&&", "||", "??" };
    const go_expected = [_][]const u8{ "&&", "||" };
    const zig_expected = [_][]const u8{ "and", "or", "orelse" };

    const ts_actual = of(.ts_family).logical_operators;
    try std.testing.expectEqual(ts_expected.len, ts_actual.len);
    for (ts_expected, ts_actual) |expected, actual| try std.testing.expectEqualStrings(expected, actual);

    const go_actual = of(.go).logical_operators;
    try std.testing.expectEqual(go_expected.len, go_actual.len);
    for (go_expected, go_actual) |expected, actual| try std.testing.expectEqualStrings(expected, actual);

    const zig_actual = of(.zig).logical_operators;
    try std.testing.expectEqual(zig_expected.len, zig_actual.len);
    for (zig_expected, zig_actual) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
}

test "family: adapters classify relative import specifiers" {
    const Case = struct { specifier: []const u8, ts: bool, go: bool, zig: bool };
    const cases = [_]Case{
        .{ .specifier = "./a", .ts = true, .go = false, .zig = false },
        .{ .specifier = "../a", .ts = true, .go = false, .zig = false },
        .{ .specifier = "./a.zig", .ts = true, .go = false, .zig = true },
        .{ .specifier = "../infra/db.zig", .ts = true, .go = false, .zig = true },
        .{ .specifier = "sibling.zig", .ts = false, .go = false, .zig = true },
        .{ .specifier = "infra/db.zig", .ts = false, .go = false, .zig = true },
        .{ .specifier = "std", .ts = false, .go = false, .zig = false },
        .{ .specifier = "github.com/x/y", .ts = false, .go = false, .zig = false },
        .{ .specifier = "", .ts = false, .go = false, .zig = false },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.ts, of(.ts_family).isRelativeImport(case.specifier));
        try std.testing.expectEqual(case.go, of(.go).isRelativeImport(case.specifier));
        try std.testing.expectEqual(case.zig, of(.zig).isRelativeImport(case.specifier));
    }
}

test "family: kindId resolves named kinds to kata enum ids" {
    try std.testing.expectEqual(
        @intFromEnum(node_kinds.ts_family.Kind.call_expression),
        of(.ts_family).kindId("call_expression", true),
    );
    try std.testing.expectEqual(
        @intFromEnum(node_kinds.go.Kind.function_declaration),
        of(.go).kindId("function_declaration", true),
    );
    try std.testing.expectEqual(
        @intFromEnum(node_kinds.zig.Kind.function_declaration),
        of(.zig).kindId("function_declaration", true),
    );
}

test "family: kindId resolves anonymous tokens into the anon range" {
    const ts_id = of(.ts_family).kindId("&&", false);
    try std.testing.expectEqual(true, ts_id >= node_kinds.ts_family.anon_base);
    try std.testing.expectEqualStrings("&&", node_kinds.ts_family.name(ts_id));

    const go_id = of(.go).kindId("&&", false);
    try std.testing.expectEqual(true, go_id >= node_kinds.go.anon_base);
    try std.testing.expectEqualStrings("&&", node_kinds.go.name(go_id));

    const zig_id = of(.zig).kindId("and", false);
    try std.testing.expectEqual(true, zig_id >= node_kinds.zig.anon_base);
    try std.testing.expectEqualStrings("and", node_kinds.zig.name(zig_id));
}

test "family: kindId returns zero for unknown names" {
    try std.testing.expectEqual(@as(u16, 0), of(.ts_family).kindId("not_a_real_node_kind", true));
    try std.testing.expectEqual(@as(u16, 0), of(.ts_family).kindId("not_a_real_token", false));
    try std.testing.expectEqual(@as(u16, 0), of(.go).kindId("not_a_real_node_kind", true));
    try std.testing.expectEqual(@as(u16, 0), of(.zig).kindId("not_a_real_node_kind", true));
}

test "family: kindId is strict about namedness" {
    try std.testing.expectEqual(@as(u16, 0), of(.ts_family).kindId("identifier", false));
    try std.testing.expectEqual(@as(u16, 0), of(.ts_family).kindId("&&", true));
}

test "family: kindId resolves dialect specific kinds family wide" {
    try std.testing.expectEqual(
        @intFromEnum(node_kinds.ts_family.Kind.jsx_element),
        of(.ts_family).kindId("jsx_element", true),
    );
    try std.testing.expectEqual(
        @intFromEnum(node_kinds.ts_family.Kind.type_assertion),
        of(.ts_family).kindId("type_assertion", true),
    );
}

test "node_kinds: id-space layout per family" {
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(node_kinds.ts_family.Kind.unknown));
    try std.testing.expectEqual(@as(u16, 185), node_kinds.ts_family.named_count);
    try std.testing.expectEqual(@as(u16, 186), node_kinds.ts_family.anon_base);
    try std.testing.expectEqual(@as(u16, 186 + 143), node_kinds.ts_family.kind_count);
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(node_kinds.go.Kind.unknown));
    try std.testing.expectEqual(@as(u16, 106), node_kinds.go.named_count);
    try std.testing.expectEqual(@as(u16, 107), node_kinds.go.anon_base);
    try std.testing.expectEqual(@as(u16, 107 + 76), node_kinds.go.kind_count);
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(node_kinds.zig.Kind.unknown));
    try std.testing.expectEqual(@as(u16, 95), node_kinds.zig.named_count);
    try std.testing.expectEqual(@as(u16, 96), node_kinds.zig.anon_base);
    try std.testing.expectEqual(@as(u16, 96 + 143), node_kinds.zig.kind_count);
}

test "node_kinds: name routes to kind_names and anon_names" {
    const anonId = @import("engine-test").node_kinds.anonId;

    try std.testing.expectEqualStrings("ERROR", of(.ts_family).kindName(0));
    try std.testing.expectEqualStrings("program", of(.ts_family).kindName(@intFromEnum(node_kinds.ts_family.Kind.program)));
    try std.testing.expectEqualStrings("&&", of(.ts_family).kindName(anonId(node_kinds.ts_family, "&&")));
    try std.testing.expectEqualStrings("ERROR", of(.ts_family).kindName(node_kinds.ts_family.kind_count));
    try std.testing.expectEqualStrings("source_file", of(.go).kindName(@intFromEnum(node_kinds.go.Kind.source_file)));
    try std.testing.expectEqualStrings("source_file", of(.zig).kindName(@intFromEnum(node_kinds.zig.Kind.source_file)));
}

test "node_kinds: ts kind remap maps grammar symbols to kata ids" {
    const language = @import("../language.zig");

    const grammar = language.grammar(.ts);
    const remap = try of(.ts_family).buildKindRemap(grammar, std.testing.allocator);
    defer std.testing.allocator.free(remap);

    try std.testing.expectEqual(@intFromEnum(node_kinds.ts_family.Kind.program), remap[grammar.idForNodeKind("program", true)]);
    try std.testing.expectEqual(@intFromEnum(node_kinds.ts_family.Kind.identifier), remap[grammar.idForNodeKind("identifier", true)]);
    try std.testing.expectEqual(@intFromEnum(node_kinds.ts_family.Kind.type_assertion), remap[grammar.idForNodeKind("type_assertion", true)]);
}

test "node_kinds: ts and tsx remaps agree on shared kinds and skip absent ones" {
    const language = @import("../language.zig");

    const ts_grammar = language.grammar(.ts);
    const tsx_grammar = language.grammar(.tsx);
    const ts_remap = try of(.ts_family).buildKindRemap(ts_grammar, std.testing.allocator);
    defer std.testing.allocator.free(ts_remap);
    const tsx_remap = try of(.ts_family).buildKindRemap(tsx_grammar, std.testing.allocator);
    defer std.testing.allocator.free(tsx_remap);

    try std.testing.expectEqual(
        ts_remap[ts_grammar.idForNodeKind("identifier", true)],
        tsx_remap[tsx_grammar.idForNodeKind("identifier", true)],
    );
    try std.testing.expectEqual(@as(u16, 0), tsx_grammar.idForNodeKind("type_assertion", true));
    try std.testing.expectEqual(@as(u16, 0), tsx_remap[0]);
    try std.testing.expectEqual(@intFromEnum(node_kinds.ts_family.Kind.jsx_element), tsx_remap[tsx_grammar.idForNodeKind("jsx_element", true)]);
    try std.testing.expectEqual(@as(u16, 0), ts_grammar.idForNodeKind("jsx_element", true));
}

test "node_kinds: anonymous tokens remap to the anon id range" {
    const anonId = @import("engine-test").node_kinds.anonId;
    const language = @import("../language.zig");

    const grammar = language.grammar(.ts);
    const remap = try of(.ts_family).buildKindRemap(grammar, std.testing.allocator);
    defer std.testing.allocator.free(remap);

    try std.testing.expectEqual(anonId(node_kinds.ts_family, "&&"), remap[grammar.idForNodeKind("&&", false)]);
    try std.testing.expectEqual(anonId(node_kinds.ts_family, "||"), remap[grammar.idForNodeKind("||", false)]);
    try std.testing.expectEqual(anonId(node_kinds.ts_family, "??"), remap[grammar.idForNodeKind("??", false)]);
}

test "node_kinds: field remap maps grammar field ids to kata field ids" {
    const language = @import("../language.zig");

    const grammar = language.grammar(.ts);
    const remap = try of(.ts_family).buildFieldRemap(grammar, std.testing.allocator);
    defer std.testing.allocator.free(remap);

    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(node_kinds.ts_family.Field.none));
    try std.testing.expectEqual(@intFromEnum(node_kinds.ts_family.Field.name), remap[grammar.fieldIdForName("name")]);
    try std.testing.expectEqual(@intFromEnum(node_kinds.ts_family.Field.value), remap[grammar.fieldIdForName("value")]);
}

test "node_kinds: remap round-trips for every parsed node (alias guard)" {
    const roundTrip = @import("engine-test").node_kinds.roundTrip;

    try roundTrip(.ts, "class C { foo() { if (a && b) return a ? b : c; for (;;) {} switch (a) {} } }");
    try roundTrip(.tsx, "const x = <div className={y}>{z}</div>; function f<T>(a: T): T { return a; }");
    try roundTrip(.go, "package main\nimport \"x\"\nfunc f() { if a && b { for {} switch {} } }\n");
    try roundTrip(.zig, "const std = @import(\"std\");\nfn f(a: bool) void { if (a and a) {} }\n");
}

test "node_kinds: go remap is its own id space" {
    const anonId = @import("engine-test").node_kinds.anonId;
    const language = @import("../language.zig");

    const grammar = language.grammar(.go);
    const remap = try of(.go).buildKindRemap(grammar, std.testing.allocator);
    defer std.testing.allocator.free(remap);

    try std.testing.expectEqual(@intFromEnum(node_kinds.go.Kind.short_var_declaration), remap[grammar.idForNodeKind("short_var_declaration", true)]);
    try std.testing.expectEqual(anonId(node_kinds.go, "&&"), remap[grammar.idForNodeKind("&&", false)]);
}

test "node_kinds: zig remap is its own id space" {
    const anonId = @import("engine-test").node_kinds.anonId;
    const language = @import("../language.zig");

    const grammar = language.grammar(.zig);
    const remap = try of(.zig).buildKindRemap(grammar, std.testing.allocator);
    defer std.testing.allocator.free(remap);

    try std.testing.expectEqual(@intFromEnum(node_kinds.zig.Kind.function_declaration), remap[grammar.idForNodeKind("function_declaration", true)]);
    try std.testing.expectEqual(anonId(node_kinds.zig, "and"), remap[grammar.idForNodeKind("and", false)]);
}
