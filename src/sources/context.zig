const std = @import("std");

const fs = @import("../fs.zig");
const lint = @import("engine");
const config = @import("config.zig");
const dsl = @import("dsl");
const loader = @import("loader.zig");
const rules_hash = @import("rules_hash.zig");

const Engine = lint.Engine;
const language = lint.language;

pub const rules_dir_name = "rules";

/// A borrowed view of one resolved ruleset and all of its lint policy.
pub const Policy = struct {
    engine: *Engine,
    resolved: config.Resolved = .{},
    rules_hash: [32]u8 = @splat(0),
    root: ?[]const u8 = null,
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena_ptr: *std.heap.ArenaAllocator,
    root: ?[]const u8,
    project_config: ?config.Config,
    resolved: config.Resolved,
    rule_set: loader.RuleSet,
    rules_hash: [32]u8,
    engine: Engine,

    pub fn policy(self: *Context) Policy {
        return .{
            .engine = &self.engine,
            .resolved = self.resolved,
            .rules_hash = self.rules_hash,
            .root = self.root,
        };
    }

    pub fn deinit(self: *Context) void {
        self.engine.deinit();
        self.rule_set.deinit();

        if (self.project_config) |*c| c.deinit();

        const child = self.arena_ptr.child_allocator;
        self.arena_ptr.deinit();

        child.destroy(self.arena_ptr);
        self.gpa.destroy(self);
    }
};

pub const Resolver = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    user_rules_dir: ?[]const u8 = null,
    global_config: ?*const config.Config = null,
    diag: config.Diagnostic = .{},

    pub fn resolve(self: *Resolver, start_path: ?[]const u8) !*Context {
        return self.create(.{ .start_path = start_path });
    }

    pub fn resolveAtRoot(self: *Resolver, root: []const u8) !*Context {
        return self.create(.{ .root = root });
    }

    const Target = union(enum) {
        start_path: ?[]const u8,
        root: []const u8,
    };

    fn create(self: *Resolver, target: Target) !*Context {
        const ctx = try self.gpa.create(Context);
        errdefer self.gpa.destroy(ctx);
        const arena_ptr = try self.gpa.create(std.heap.ArenaAllocator);
        errdefer self.gpa.destroy(arena_ptr);
        arena_ptr.* = .init(self.gpa);
        errdefer arena_ptr.deinit();

        const arena = arena_ptr.allocator();
        const root = switch (target) {
            .start_path => |path| try self.discoverRoot(arena, path),
            .root => |r| try arena.dupe(u8, r),
        };

        return self.build(ctx, arena_ptr, root);
    }

    fn discoverRoot(self: *Resolver, arena: std.mem.Allocator, start_path: ?[]const u8) !?[]const u8 {
        const path = start_path orelse return null;

        return try fs.discover.findProjectRoot(self.io, arena, path);
    }

    fn build(self: *Resolver, ctx: *Context, arena_ptr: *std.heap.ArenaAllocator, root: ?[]const u8) !*Context {
        const arena = arena_ptr.allocator();

        var project_config: ?config.Config = null;
        errdefer if (project_config) |*c| c.deinit();
        var project_rules_dir: ?[]const u8 = null;

        if (root) |r| {
            const kata_dir = try fs.path.join(arena, r, fs.discover.project_dir_name);
            const rules_dir = try fs.path.join(arena, kata_dir, rules_dir_name);
            if (try fs.discover.isDirectory(self.io, rules_dir)) project_rules_dir = rules_dir;
            const yaml_path = try fs.config.rulesPath(arena, kata_dir);
            if (try fs.config.readRulesYaml(self.io, arena, yaml_path)) |source| {
                self.diag = .{};
                project_config = try config.parse(self.gpa, source, &self.diag);
            }
        }

        var rule_set = try loader.load(arena, self.io, .{
            .user_dir = self.user_rules_dir,
            .project_dir = project_rules_dir,
        });

        errdefer rule_set.deinit();

        const resolved = try config.resolve(arena, self.global_config, if (project_config) |*c| c else null);
        config.applySelection(&rule_set, resolved);

        ctx.* = .{
            .gpa = self.gpa,
            .arena_ptr = arena_ptr,
            .root = root,
            .project_config = project_config,
            .resolved = resolved,
            .rule_set = rule_set,
            .rules_hash = rules_hash.compute(&rule_set, resolved),
            .engine = undefined,
        };

        ctx.engine = Engine.init(self.gpa, &ctx.rule_set, dsl.engine_compiler.ruleCompiler(), resolved.settings);

        return ctx;
    }
};

test "context: no start path resolves the global context" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/my-user-rule.kata", .data = test_fixture.kata_ident });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    my-user-rule:\n");
    defer global.deinit();

    var r = test_fixture.resolver(try s.path("user"), &global);
    const ctx = try r.resolve(null);
    defer ctx.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), ctx.root);
    try std.testing.expectEqualStrings(test_fixture.kata_ident, test_fixture.ruleSource(&ctx.rule_set, .ts, "my-user-rule").?);
    try std.testing.expectEqual(false, ctx.resolved.warn_on_existing_errors);
}

test "context: anchored file loads project rules on top of user rules" {
    const test_fixture = @import("../test_fixture.zig");

    const kata_shared_user =
        \\rule shared-rule {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "user" }
        \\}
    ;

    const kata_shared_project =
        \\rule shared-rule {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "project" }
        \\}
    ;

    const kata_project_only =
        \\rule project-only {
        \\  lang ts
        \\  match call_expression @match
        \\  emit @match { message "call" }
        \\}
    ;

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/shared-rule.kata", .data = kata_shared_user });
    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/shared-rule.kata", .data = kata_shared_project });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/project-only.kata", .data = kata_project_only });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    shared-rule:\n    project-only:\n");
    defer global.deinit();

    var r = test_fixture.resolver(try s.path("user"), &global);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try std.testing.expect(ctx.root != null);
    try std.testing.expect(std.mem.endsWith(u8, ctx.root.?, "proj"));
    try std.testing.expectEqualStrings(kata_shared_project, test_fixture.ruleSource(&ctx.rule_set, .ts, "shared-rule").?);
    try std.testing.expectEqualStrings(kata_project_only, test_fixture.ruleSource(&ctx.rule_set, .ts, "project-only").?);
    try std.testing.expectEqual(@as(usize, 0), ctx.rule_set.warnings.items.len);
}

test "context: project rules.yaml overrides the matching global rule" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/drop-me.kata", .data = test_fixture.kata_ident });
    try s.tmp.dir.createDirPath(io, "proj/.kata");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "warn-on-existing-errors: true\nrules:\n  ts:\n    drop-me:\n      enabled: false\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    drop-me:\n");
    defer global.deinit();

    var r = test_fixture.resolver(try s.path("user"), &global);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try std.testing.expectEqual(true, ctx.resolved.warn_on_existing_errors);
    try std.testing.expectEqual(@as(?[]const u8, null), test_fixture.ruleSource(&ctx.rule_set, .ts, "drop-me"));
}

test "context: undeclared rules stay inactive" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/undeclared.kata", .data = test_fixture.kata_ident });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), test_fixture.ruleSource(&ctx.rule_set, .ts, "undeclared"));
    try std.testing.expectEqual(@as(usize, 0), ctx.rule_set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), ctx.rule_set.get(.tsx).len);
    try std.testing.expectEqual(@as(usize, 0), ctx.rule_set.get(.go).len);
}

test "context: project rules.yaml enables its own rules" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "rules:\n  ts:\n    local:\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/local.kata", .data = test_fixture.kata_ident });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try std.testing.expectEqualStrings(test_fixture.kata_ident, test_fixture.ruleSource(&ctx.rule_set, .ts, "local").?);
}

test "context: project without rules dir or rules.yaml keeps global behavior" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "proj/.kata");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var global = try test_fixture.parseGlobal("warn-on-existing-errors: true\n");
    defer global.deinit();

    var r = test_fixture.resolver(null, &global);
    const ctx = try r.resolve(try s.path("proj/src/main.ts"));
    defer ctx.deinit();

    try std.testing.expect(ctx.root != null);
    try std.testing.expectEqual(true, ctx.resolved.warn_on_existing_errors);
}

test "context: start path outside any project falls back to global config" {
    const test_fixture = @import("../test_fixture.zig");

    var global = try test_fixture.parseGlobal("warn-on-existing-errors: true\n");
    defer global.deinit();

    var r = test_fixture.resolver(null, &global);
    const ctx = try r.resolve("/kata-context-test-absent/pkg/main.go");
    defer ctx.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), ctx.root);
    try std.testing.expectEqual(true, ctx.resolved.warn_on_existing_errors);
}

test "context: malformed project rules.yaml surfaces the parse error" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "proj/.kata");
    try s.tmp.dir.createDirPath(io, "proj/src");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "nonsense: true\n" });
    try s.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.ts", .data = "const x = 1;\n" });

    var r = test_fixture.resolver(null, null);
    const got = r.resolve(try s.path("proj/src/main.ts"));
    try std.testing.expectError(error.UnknownTopLevelKey, got);
    try std.testing.expectEqual(@as(u32, 1), r.diag.line);
}

test "context: rules hash is stable for identical inputs" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/local.kata", .data = test_fixture.kata_local_old });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n");
    defer global.deinit();

    var r = test_fixture.resolver(try s.path("user"), &global);

    const first = try r.resolve(null);
    const first_hash = first.rules_hash;
    first.deinit();

    const second = try r.resolve(null);
    defer second.deinit();

    try std.testing.expectEqualSlices(u8, &first_hash, &second.rules_hash);
}

test "context: rules hash changes with rule text" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/local.kata", .data = test_fixture.kata_local_old });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n");
    defer global.deinit();

    var r = test_fixture.resolver(try s.path("user"), &global);
    const before = try r.resolve(null);
    const before_hash = before.rules_hash;
    before.deinit();

    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/local.kata", .data = test_fixture.kata_local_new });

    const after = try r.resolve(null);
    defer after.deinit();

    try std.testing.expect(!std.mem.eql(u8, &before_hash, &after.rules_hash));
}

test "context: rules hash changes with configured severity" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/local.kata", .data = test_fixture.kata_local_old });

    var plain = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n");
    defer plain.deinit();
    var warned = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n      severity: warn\n");
    defer warned.deinit();

    var r_plain = test_fixture.resolver(try s.path("user"), &plain);
    const plain_ctx = try r_plain.resolve(null);
    const plain_hash = plain_ctx.rules_hash;
    plain_ctx.deinit();

    var r_warned = test_fixture.resolver(try s.path("user"), &warned);
    const warned_ctx = try r_warned.resolve(null);
    defer warned_ctx.deinit();

    try std.testing.expect(!std.mem.eql(u8, &plain_hash, &warned_ctx.rules_hash));
}

test "context: rules hash changes with the match cap" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    var s = try test_fixture.TmpProject.init();
    defer s.deinit();

    try s.tmp.dir.createDirPath(io, "user/ts");
    try s.tmp.dir.writeFile(io, .{ .sub_path = "user/ts/local.kata", .data = test_fixture.kata_local_old });

    var plain = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n");
    defer plain.deinit();
    var capped = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\nmax-matches-per-file: 3\n");
    defer capped.deinit();

    var r_plain = test_fixture.resolver(try s.path("user"), &plain);
    const plain_ctx = try r_plain.resolve(null);
    const plain_hash = plain_ctx.rules_hash;
    plain_ctx.deinit();

    var r_capped = test_fixture.resolver(try s.path("user"), &capped);
    const capped_ctx = try r_capped.resolve(null);
    defer capped_ctx.deinit();

    try std.testing.expect(!std.mem.eql(u8, &plain_hash, &capped_ctx.rules_hash));
}
