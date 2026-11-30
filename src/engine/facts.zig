const std = @import("std");

const diagnostic = @import("diagnostic.zig");
const dispatch = @import("dispatch.zig");
const family_mod = @import("family/family.zig");
const language = @import("language.zig");
const lexical_path = @import("shared").lexical_path;
const MatchWorkspace = @import("match_workspace.zig").MatchWorkspace;
const OwnedArena = @import("shared").owned_arena.OwnedArena;
const query = @import("query.zig");
const Node = @import("node.zig").Node;

pub const ClassDef = struct {
    name: []const u8,
    start: u32,
    end: u32,
    range: diagnostic.Range,
};

pub const MethodDef = struct {
    name: []const u8,
    container: []const u8,
    start: u32,
    end: u32,
    range: diagnostic.Range,
};

pub const TypedDecl = struct {
    name: []const u8,
    type_name: []const u8,
    start: u32,
    range: diagnostic.Range,
};

pub const Call = struct {
    receiver: []const u8,
    method: []const u8,
    container: []const u8,
    start: u32,
    range: diagnostic.Range,
};

pub const Import = struct {
    name: []const u8,
    source: []const u8,
    start: u32,
    range: diagnostic.Range,
};

pub const FileFacts = struct {
    arena: *OwnedArena,
    path: []const u8,
    lang: language.Name,
    classes: []const ClassDef,
    methods: []const MethodDef,
    typed_decls: []const TypedDecl,
    calls: []const Call,
    imports: []const Import,

    pub fn deinit(self: *FileFacts) void {
        self.arena.deinit();
    }
};

pub const Role = enum {
    class_node,
    class_name,
    method_node,
    method_name,
    method_recv,
    decl_name,
    decl_type,
    decl_ctor,
    call_node,
    call_receiver,
    call_method,
    import_name,
    import_source,
};

const role_count = @typeInfo(Role).@"enum".fields.len;

const Lists = struct {
    classes: std.ArrayList(ClassDef) = .empty,
    methods: std.ArrayList(MethodDef) = .empty,
    typed_decls: std.ArrayList(TypedDecl) = .empty,
    calls: std.ArrayList(Call) = .empty,
    imports: std.ArrayList(Import) = .empty,
};

const ExtractionSink = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    constructor_prefix: ?[]const u8,
    lists: *Lists,

    pub fn emit(self: *ExtractionSink, bindings: []const ?Node) std.mem.Allocator.Error!query.ScanControl {
        try assemble(self.arena, self.source, .{ .nodes = bindings }, self.constructor_prefix, self.lists);
        return .continue_scan;
    }
};

pub fn receiverType(file: *const FileFacts, receiver: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;

    for (file.typed_decls) |decl| {
        if (!std.mem.eql(u8, decl.name, receiver)) continue;

        if (found) |existing| {
            if (!std.mem.eql(u8, existing, decl.type_name)) return null;
        } else {
            found = decl.type_name;
        }
    }

    return found;
}

pub fn resolveImportSource(
    allocator: std.mem.Allocator,
    fam: family_mod.Family,
    importer_path: []const u8,
    specifier: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (!family_mod.of(fam).isRelativeImport(specifier)) return specifier;

    return lexical_path.resolveRelativeToFile(allocator, importer_path, specifier);
}

pub fn extract(
    gpa: std.mem.Allocator,
    index: dispatch.PatternIndex,
    root: Node,
    source: []const u8,
    path: []const u8,
    lang: language.Name,
) !FileFacts {
    const owned_arena = try OwnedArena.create(gpa);
    errdefer owned_arena.deinit();
    const arena = owned_arena.allocator();

    var lists: Lists = .{};

    const adapter = family_mod.of(lang.family());

    var workspace = MatchWorkspace.init(gpa);
    defer workspace.deinit();
    try workspace.ensureCapacity(role_count);

    var nodes = root.preorder();
    while (nodes.next()) |candidate| {
        for (index.get(candidate.kindId())) |pattern_index| {
            std.debug.assert(pattern_index < adapter.fact_patterns.len);
            const pattern = &adapter.fact_patterns[pattern_index];
            var sink: ExtractionSink = .{
                .arena = arena,
                .source = source,
                .constructor_prefix = adapter.constructor_prefix,
                .lists = &lists,
            };
            try query.streamAtWithWorkspace(&workspace, pattern, role_count, source, candidate, &sink);
        }
    }

    sortByStart(ClassDef, lists.classes.items);
    sortByStart(MethodDef, lists.methods.items);
    sortByStart(TypedDecl, lists.typed_decls.items);
    sortByStart(Call, lists.calls.items);
    sortByStart(Import, lists.imports.items);

    adapter.resolveContainers(lists.classes.items, lists.methods.items, lists.calls.items);

    const result: FileFacts = .{
        .arena = owned_arena,
        .path = try arena.dupe(u8, path),
        .lang = lang,
        .classes = lists.classes.items,
        .methods = lists.methods.items,
        .typed_decls = lists.typed_decls.items,
        .calls = lists.calls.items,
        .imports = lists.imports.items,
    };
    owned_arena.makeStatic();
    return result;
}

pub fn cap(role: Role) query.CaptureId {
    return @intFromEnum(role);
}

fn assemble(
    arena: std.mem.Allocator,
    source: []const u8,
    match: query.Match,
    constructor_prefix: ?[]const u8,
    lists: *Lists,
) !void {
    if (match.get(cap(.method_name))) |name_node| {
        const span_node = match.get(cap(.method_node)) orelse name_node;

        try lists.methods.append(arena, .{
            .name = try nodeText(arena, source, name_node),
            .container = if (match.get(cap(.method_recv))) |recv| try nodeText(arena, source, recv) else "",
            .start = span_node.startByte(),
            .end = span_node.endByte(),
            .range = span_node.range(),
        });

        return;
    }
    if (match.get(cap(.class_name))) |name_node| {
        const span_node = match.get(cap(.class_node)) orelse name_node;

        try lists.classes.append(arena, .{
            .name = try nodeText(arena, source, name_node),
            .start = span_node.startByte(),
            .end = span_node.endByte(),
            .range = span_node.range(),
        });
    }

    if (match.get(cap(.decl_name))) |name_node| {
        if (!isFirstInExpressionList(name_node)) return;

        const type_name = try declTypeName(arena, source, match, constructor_prefix) orelse return;

        try lists.typed_decls.append(arena, .{
            .name = try nodeText(arena, source, name_node),
            .type_name = type_name,
            .start = name_node.startByte(),
            .range = name_node.range(),
        });

        return;
    }

    if (match.get(cap(.call_method))) |method_node| {
        const span_node = match.get(cap(.call_node)) orelse method_node;

        try lists.calls.append(arena, .{
            .receiver = if (match.get(cap(.call_receiver))) |recv| try nodeText(arena, source, recv) else "",
            .method = try nodeText(arena, source, method_node),
            .container = "",
            .start = span_node.startByte(),
            .range = span_node.range(),
        });

        return;
    }

    if (match.get(cap(.import_source))) |source_node| {
        const raw = try nodeText(arena, source, source_node);

        try lists.imports.append(arena, .{
            .name = if (match.get(cap(.import_name))) |name| try nodeText(arena, source, name) else "",
            .source = std.mem.trim(u8, raw, "\""),
            .start = source_node.startByte(),
            .range = source_node.range(),
        });

        return;
    }
}

fn isFirstInExpressionList(name_node: Node) bool {
    const parent = name_node.parent() orelse return true;
    if (!std.mem.eql(u8, parent.kind(), "expression_list")) return true;

    const first = parent.namedChild(0) orelse return false;

    return first.eql(name_node);
}

fn declTypeName(
    arena: std.mem.Allocator,
    source: []const u8,
    match: query.Match,
    constructor_prefix: ?[]const u8,
) !?[]const u8 {
    if (match.get(cap(.decl_type))) |type_node| return try nodeText(arena, source, type_node);

    const prefix = constructor_prefix orelse return null;
    const ctor_node = match.get(cap(.decl_ctor)) orelse return null;
    const ctor = nodeSlice(source, ctor_node);

    if (!std.mem.startsWith(u8, ctor, prefix)) return null;

    const type_name = ctor[prefix.len..];

    if (type_name.len == 0) return null;

    return try arena.dupe(u8, type_name);
}

fn sortByStart(comptime T: type, items: []T) void {
    std.mem.sort(T, items, {}, struct {
        fn lessThan(_: void, a: T, b: T) bool {
            return a.start < b.start;
        }
    }.lessThan);
}

fn nodeSlice(source: []const u8, node: Node) []const u8 {
    return source[node.startByte()..node.endByte()];
}

fn nodeText(arena: std.mem.Allocator, source: []const u8, node: Node) ![]const u8 {
    return arena.dupe(u8, nodeSlice(source, node));
}

test "facts: zig import sources resolve against the importing file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings("src/domain/sibling.zig", (try resolveImportSource(allocator, .zig, "src/domain/order.zig", "sibling.zig")).?);
    try std.testing.expectEqualStrings("src/infra/db.zig", (try resolveImportSource(allocator, .zig, "src/main.zig", "infra/db.zig")).?);
    try std.testing.expectEqualStrings("src/infra/db.zig", (try resolveImportSource(allocator, .zig, "src/domain/order.zig", "../infra/db.zig")).?);
    try std.testing.expectEqualStrings("std", (try resolveImportSource(allocator, .zig, "src/domain/order.zig", "std")).?);
    try std.testing.expectEqualStrings("pkg", (try resolveImportSource(allocator, .zig, "src/domain/order.zig", "pkg")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveImportSource(allocator, .zig, "order.zig", "../escape.zig"));
}

test "facts: zig typed decls see through optional pointers, slices, and qualified initializers" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    const src =
        "const db = @import(\"../infra/db.zig\");\n" ++
        "const Node = struct {\n" ++
        "    parent: ?*Node,\n" ++
        "    items: []const Node,\n" ++
        "    names: []Node,\n" ++
        "    conn: ?*db.Conn,\n" ++
        "    pub fn make() void {\n" ++
        "        const pr = db.Conn{};\n" ++
        "        const pp = &db.Conn{};\n" ++
        "        _ = pr;\n" ++
        "        _ = pp;\n" ++
        "    }\n" ++
        "};\n";

    var ff = try engine.extractFacts(gpa, src, .zig, "src/tree/node.zig");
    defer ff.deinit();

    const expected_decls = [_]struct { name: []const u8, type_name: []const u8, line: u32 }{
        .{ .name = "parent", .type_name = "Node", .line = 2 },
        .{ .name = "items", .type_name = "Node", .line = 3 },
        .{ .name = "names", .type_name = "Node", .line = 4 },
        .{ .name = "conn", .type_name = "Conn", .line = 5 },
        .{ .name = "pr", .type_name = "Conn", .line = 7 },
        .{ .name = "pp", .type_name = "Conn", .line = 8 },
    };
    try std.testing.expectEqual(expected_decls.len, ff.typed_decls.len);
    for (expected_decls, ff.typed_decls) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.type_name, got.type_name);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }
}

test "facts: ts extraction covers classes, methods, decls, calls, and imports" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    const src =
        "import { UserRepository } from \"./user-repository\";\n" ++
        "\n" ++
        "class OrderService {\n" ++
        "  private repo: UserRepository;\n" ++
        "\n" ++
        "  constructor(repo: UserRepository) {\n" ++
        "    this.repo = repo;\n" ++
        "    this.cache = new Cache();\n" ++
        "  }\n" ++
        "\n" ++
        "  create(order: Order) {\n" ++
        "    this.repo.save(order);\n" ++
        "    const local = new UserRepository();\n" ++
        "    local.find(1);\n" ++
        "  }\n" ++
        "}\n" ++
        "\n" ++
        "function helper(repo: UserRepository) {\n" ++
        "  repo.find(2);\n" ++
        "}\n";

    var ff = try engine.extractFacts(gpa, src, .ts, "src/order-service.ts");
    defer ff.deinit();

    try std.testing.expectEqualStrings("src/order-service.ts", ff.path);

    try std.testing.expectEqual(@as(usize, 1), ff.classes.len);
    try std.testing.expectEqualStrings("OrderService", ff.classes[0].name);
    try std.testing.expectEqual(@as(u32, 2), ff.classes[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 0), ff.classes[0].range.start.column);

    try std.testing.expectEqual(@as(usize, 2), ff.methods.len);
    try std.testing.expectEqualStrings("constructor", ff.methods[0].name);
    try std.testing.expectEqualStrings("OrderService", ff.methods[0].container);
    try std.testing.expectEqual(@as(u32, 5), ff.methods[0].range.start.line);
    try std.testing.expectEqualStrings("create", ff.methods[1].name);
    try std.testing.expectEqualStrings("OrderService", ff.methods[1].container);
    try std.testing.expectEqual(@as(u32, 10), ff.methods[1].range.start.line);

    const expected_decls = [_]struct { name: []const u8, type_name: []const u8, line: u32 }{
        .{ .name = "repo", .type_name = "UserRepository", .line = 3 },
        .{ .name = "repo", .type_name = "UserRepository", .line = 5 },
        .{ .name = "cache", .type_name = "Cache", .line = 7 },
        .{ .name = "order", .type_name = "Order", .line = 10 },
        .{ .name = "local", .type_name = "UserRepository", .line = 12 },
        .{ .name = "repo", .type_name = "UserRepository", .line = 17 },
    };
    try std.testing.expectEqual(expected_decls.len, ff.typed_decls.len);
    for (expected_decls, ff.typed_decls) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.type_name, got.type_name);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    const expected_calls = [_]struct { receiver: []const u8, method: []const u8, container: []const u8, line: u32 }{
        .{ .receiver = "repo", .method = "save", .container = "OrderService", .line = 11 },
        .{ .receiver = "local", .method = "find", .container = "OrderService", .line = 13 },
        .{ .receiver = "repo", .method = "find", .container = "", .line = 18 },
    };
    try std.testing.expectEqual(expected_calls.len, ff.calls.len);
    for (expected_calls, ff.calls) |want, got| {
        try std.testing.expectEqualStrings(want.receiver, got.receiver);
        try std.testing.expectEqualStrings(want.method, got.method);
        try std.testing.expectEqualStrings(want.container, got.container);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    try std.testing.expectEqual(@as(usize, 1), ff.imports.len);
    try std.testing.expectEqualStrings("UserRepository", ff.imports[0].name);
    try std.testing.expectEqualStrings("./user-repository", ff.imports[0].source);
    try std.testing.expectEqual(@as(u32, 0), ff.imports[0].range.start.line);
    try std.testing.expectEqual(@as(u32, 32), ff.imports[0].range.start.column);
}

test "facts: go extraction covers types, methods, decls, calls, and imports" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    const src =
        "package main\n" ++
        "\n" ++
        "import \"example.com/repo\"\n" ++
        "\n" ++
        "type UserRepository struct{}\n" ++
        "\n" ++
        "func (r *UserRepository) Find(id int) {}\n" ++
        "\n" ++
        "type OrderService struct {\n" ++
        "\trepo UserRepository\n" ++
        "}\n" ++
        "\n" ++
        "func (s *OrderService) Create() {\n" ++
        "\ts.repo.Save()\n" ++
        "\tr := NewUserRepository()\n" ++
        "\tr.Find(1)\n" ++
        "\tu := &UserRepository{}\n" ++
        "\tu.Find(2)\n" ++
        "}\n";

    var ff = try engine.extractFacts(gpa, src, .go, "internal/order/service.go");
    defer ff.deinit();

    try std.testing.expectEqual(@as(usize, 2), ff.classes.len);
    try std.testing.expectEqualStrings("UserRepository", ff.classes[0].name);
    try std.testing.expectEqual(@as(u32, 4), ff.classes[0].range.start.line);
    try std.testing.expectEqualStrings("OrderService", ff.classes[1].name);
    try std.testing.expectEqual(@as(u32, 8), ff.classes[1].range.start.line);

    try std.testing.expectEqual(@as(usize, 2), ff.methods.len);
    try std.testing.expectEqualStrings("Find", ff.methods[0].name);
    try std.testing.expectEqualStrings("UserRepository", ff.methods[0].container);
    try std.testing.expectEqualStrings("Create", ff.methods[1].name);
    try std.testing.expectEqualStrings("OrderService", ff.methods[1].container);

    const expected_decls = [_]struct { name: []const u8, type_name: []const u8, line: u32 }{
        .{ .name = "r", .type_name = "UserRepository", .line = 6 },
        .{ .name = "id", .type_name = "int", .line = 6 },
        .{ .name = "repo", .type_name = "UserRepository", .line = 9 },
        .{ .name = "s", .type_name = "OrderService", .line = 12 },
        .{ .name = "r", .type_name = "UserRepository", .line = 14 },
        .{ .name = "u", .type_name = "UserRepository", .line = 16 },
    };
    try std.testing.expectEqual(expected_decls.len, ff.typed_decls.len);
    for (expected_decls, ff.typed_decls) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.type_name, got.type_name);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    const expected_calls = [_]struct { receiver: []const u8, method: []const u8, container: []const u8, line: u32 }{
        .{ .receiver = "repo", .method = "Save", .container = "OrderService", .line = 13 },
        .{ .receiver = "r", .method = "Find", .container = "OrderService", .line = 15 },
        .{ .receiver = "u", .method = "Find", .container = "OrderService", .line = 17 },
    };
    try std.testing.expectEqual(expected_calls.len, ff.calls.len);
    for (expected_calls, ff.calls) |want, got| {
        try std.testing.expectEqualStrings(want.receiver, got.receiver);
        try std.testing.expectEqualStrings(want.method, got.method);
        try std.testing.expectEqualStrings(want.container, got.container);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    try std.testing.expectEqual(@as(usize, 1), ff.imports.len);
    try std.testing.expectEqualStrings("", ff.imports[0].name);
    try std.testing.expectEqualStrings("example.com/repo", ff.imports[0].source);
}

test "facts: zig extraction covers containers, methods, decls, calls, and imports" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    const src =
        "const std = @import(\"std\");\n" ++
        "const db = @import(\"../infra/db.zig\");\n" ++
        "const Pool = @import(\"../infra/pool.zig\").Pool;\n" ++
        "const UserRepository = struct {\n" ++
        "    pub fn find(self: *UserRepository, id: u32) void {\n" ++
        "        _ = self;\n" ++
        "        _ = id;\n" ++
        "    }\n" ++
        "};\n" ++
        "const OrderService = struct {\n" ++
        "    repo: UserRepository,\n" ++
        "    conn: ?db.Conn,\n" ++
        "    pub fn create(self: *OrderService) void {\n" ++
        "        self.repo.save();\n" ++
        "        const r = UserRepository{};\n" ++
        "        r.find(1);\n" ++
        "        const u = &UserRepository{};\n" ++
        "        u.find(2);\n" ++
        "        r.repo.save();\n" ++
        "    }\n" ++
        "};\n" ++
        "fn helper(conn: *db.Conn, pool: Pool) void {\n" ++
        "    const local: db.Conn = conn.*;\n" ++
        "    local.close();\n" ++
        "    pool.drain();\n" ++
        "    const again: Pool = pool;\n" ++
        "}\n";

    var ff = try engine.extractFacts(gpa, src, .zig, "src/service/order.zig");
    defer ff.deinit();

    try std.testing.expectEqual(@as(usize, 2), ff.classes.len);
    try std.testing.expectEqualStrings("UserRepository", ff.classes[0].name);
    try std.testing.expectEqual(@as(u32, 3), ff.classes[0].range.start.line);
    try std.testing.expectEqualStrings("OrderService", ff.classes[1].name);
    try std.testing.expectEqual(@as(u32, 9), ff.classes[1].range.start.line);

    const expected_methods = [_]struct { name: []const u8, container: []const u8, line: u32 }{
        .{ .name = "find", .container = "UserRepository", .line = 4 },
        .{ .name = "create", .container = "OrderService", .line = 12 },
        .{ .name = "helper", .container = "", .line = 21 },
    };
    try std.testing.expectEqual(expected_methods.len, ff.methods.len);
    for (expected_methods, ff.methods) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.container, got.container);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    const expected_decls = [_]struct { name: []const u8, type_name: []const u8, line: u32 }{
        .{ .name = "self", .type_name = "UserRepository", .line = 4 },
        .{ .name = "repo", .type_name = "UserRepository", .line = 10 },
        .{ .name = "conn", .type_name = "Conn", .line = 11 },
        .{ .name = "self", .type_name = "OrderService", .line = 12 },
        .{ .name = "r", .type_name = "UserRepository", .line = 14 },
        .{ .name = "u", .type_name = "UserRepository", .line = 16 },
        .{ .name = "conn", .type_name = "Conn", .line = 21 },
        .{ .name = "pool", .type_name = "Pool", .line = 21 },
        .{ .name = "local", .type_name = "Conn", .line = 22 },
        .{ .name = "again", .type_name = "Pool", .line = 25 },
    };
    try std.testing.expectEqual(expected_decls.len, ff.typed_decls.len);
    for (expected_decls, ff.typed_decls) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.type_name, got.type_name);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    const expected_calls = [_]struct { receiver: []const u8, method: []const u8, container: []const u8, line: u32 }{
        .{ .receiver = "repo", .method = "save", .container = "OrderService", .line = 13 },
        .{ .receiver = "r", .method = "find", .container = "OrderService", .line = 15 },
        .{ .receiver = "u", .method = "find", .container = "OrderService", .line = 17 },
        .{ .receiver = "local", .method = "close", .container = "", .line = 23 },
        .{ .receiver = "pool", .method = "drain", .container = "", .line = 24 },
    };
    try std.testing.expectEqual(expected_calls.len, ff.calls.len);
    for (expected_calls, ff.calls) |want, got| {
        try std.testing.expectEqualStrings(want.receiver, got.receiver);
        try std.testing.expectEqualStrings(want.method, got.method);
        try std.testing.expectEqualStrings(want.container, got.container);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }

    const expected_imports = [_]struct { name: []const u8, source: []const u8, line: u32 }{
        .{ .name = "std", .source = "std", .line = 0 },
        .{ .name = "db", .source = "../infra/db.zig", .line = 1 },
        .{ .name = "Pool", .source = "../infra/pool.zig", .line = 2 },
    };
    try std.testing.expectEqual(expected_imports.len, ff.imports.len);
    for (expected_imports, ff.imports) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.source, got.source);
        try std.testing.expectEqual(want.line, got.range.start.line);
    }
}

test "facts: multi-name short var declarations bind only the first name" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    const src =
        "package main\n" ++
        "func f() {\n" ++
        "\tr, err := NewUserRepository()\n" ++
        "\t_ = err\n" ++
        "\t_ = r\n" ++
        "}\n";

    var ff = try engine.extractFacts(gpa, src, .go, "main.go");
    defer ff.deinit();

    try std.testing.expectEqual(@as(usize, 1), ff.typed_decls.len);
    try std.testing.expectEqualStrings("r", ff.typed_decls[0].name);
    try std.testing.expectEqualStrings("UserRepository", ff.typed_decls[0].type_name);
}

test "facts: non-constructor call initializers are not typed decls" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    const src =
        "package main\n" ++
        "func f() {\n" ++
        "\tx := compute()\n" ++
        "\t_ = x\n" ++
        "}\n";

    var ff = try engine.extractFacts(gpa, src, .go, "main.go");
    defer ff.deinit();

    try std.testing.expectEqual(@as(usize, 0), ff.typed_decls.len);
}
