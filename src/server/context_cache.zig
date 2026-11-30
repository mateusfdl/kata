const std = @import("std");

const fs = @import("../fs.zig");
const sources = @import("../sources.zig");
const file_diagnostics_cache = @import("file_diagnostics_cache.zig");

const context = sources.context;

pub const Cache = struct {
    gpa: std.mem.Allocator,
    resolver: *context.Resolver,
    entries: std.StringHashMapUnmanaged(*Entry),

    pub const Entry = struct {
        ctx: *context.Context,
        diagnostics_cache: file_diagnostics_cache.FileDiagnosticsCache,
        fingerprint: u64,
    };

    pub fn init(gpa: std.mem.Allocator, resolver: *context.Resolver) Cache {
        return .{ .gpa = gpa, .resolver = resolver, .entries = .empty };
    }

    pub fn deinit(self: *Cache) void {
        var it = self.entries.iterator();

        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.destroyEntry(kv.value_ptr.*);
        }

        self.entries.deinit(self.gpa);
    }

    pub fn acquire(self: *Cache, scratch: std.mem.Allocator, start_path: ?[]const u8) !?*Entry {
        const path = start_path orelse return null;
        const root = (try fs.discover.findProjectRoot(self.resolver.io, scratch, path)) orelse return null;
        const current = try projectFingerprint(self.resolver.io, scratch, root);

        if (self.entries.get(root)) |entry| {
            if (entry.fingerprint == current) return entry;

            var fresh_cache = try file_diagnostics_cache.FileDiagnosticsCache.init(self.gpa, file_diagnostics_cache.default_capacity);
            const fresh_ctx = self.resolver.resolveAtRoot(root) catch |err| {
                fresh_cache.deinit();
                const removed = self.entries.fetchRemove(root).?;
                self.gpa.free(removed.key);
                self.destroyEntry(removed.value);

                return err;
            };

            entry.ctx.deinit();
            entry.diagnostics_cache.deinit();
            entry.* = .{ .ctx = fresh_ctx, .diagnostics_cache = fresh_cache, .fingerprint = current };

            return entry;
        }

        const entry = try self.gpa.create(Entry);
        errdefer self.gpa.destroy(entry);
        var fresh_cache = try file_diagnostics_cache.FileDiagnosticsCache.init(self.gpa, file_diagnostics_cache.default_capacity);
        errdefer fresh_cache.deinit();
        const ctx = try self.resolver.resolveAtRoot(root);
        errdefer ctx.deinit();
        const key = try self.gpa.dupe(u8, root);
        errdefer self.gpa.free(key);

        entry.* = .{ .ctx = ctx, .diagnostics_cache = fresh_cache, .fingerprint = current };
        try self.entries.put(self.gpa, key, entry);

        return entry;
    }

    fn destroyEntry(self: *Cache, entry: *Entry) void {
        entry.ctx.deinit();
        entry.diagnostics_cache.deinit();
        self.gpa.destroy(entry);
    }
};

fn projectFingerprint(io: std.Io, scratch: std.mem.Allocator, root: []const u8) !u64 {
    var acc: u64 = 0;
    const kata_dir = try fs.path.join(scratch, root, fs.discover.project_dir_name);

    const yaml_path = try fs.config.rulesPath(scratch, kata_dir);
    if (statOptional(io, yaml_path)) |st| acc ^= entryHash("", "rules.yaml", st);

    const rules_path = try fs.path.join(scratch, kata_dir, context.rules_dir_name);
    var rules_dir = std.Io.Dir.cwd().openDir(io, rules_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return acc,
        else => return err,
    };
    defer rules_dir.close(io);

    var dirs = rules_dir.iterate();
    while (try dirs.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var lang_dir = try rules_dir.openDir(io, entry.name, .{ .iterate = true });
        defer lang_dir.close(io);

        var files = lang_dir.iterate();
        while (try files.next(io)) |fentry| {
            if (fentry.kind != .file) continue;
            if (fs.rules.ruleId(fentry.name) == null) continue;

            const st = try lang_dir.statFile(io, fentry.name, .{});

            acc ^= entryHash(entry.name, fentry.name, st);
        }
    }

    return acc;
}

fn statOptional(io: std.Io, path: []const u8) ?std.Io.File.Stat {
    return fs.file.stat(io, path) catch return null;
}

fn entryHash(dir_name: []const u8, file_name: []const u8, st: std.Io.File.Stat) u64 {
    var hasher = std.hash.Wyhash.init(0);

    hasher.update(dir_name);
    hasher.update("/");
    hasher.update(file_name);
    hasher.update(std.mem.asBytes(&st.size));

    const mtime = st.mtime.toMilliseconds();

    hasher.update(std.mem.asBytes(&mtime));

    return hasher.final();
}

test "cache: no start path yields no project context" {
    const test_fixture = @import("../test_fixture.zig");

    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    var resolver = test_fixture.resolver(null, null);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    try std.testing.expectEqual(@as(?*Cache.Entry, null), try cache.acquire(project.arena.allocator(), null));
}

test "cache: start path outside any project yields no project context" {
    const test_fixture = @import("../test_fixture.zig");

    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    var resolver = test_fixture.resolver(null, null);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    try std.testing.expectEqual(@as(?*Cache.Entry, null), try cache.acquire(project.arena.allocator(), "/kata-context-test-absent/pkg/main.go"));
}

test "cache: same project resolves once and is reused" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try project.tmp.dir.createDirPath(io, "proj/src");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/local.kata", .data = test_fixture.kata_ident });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/a.ts", .data = "const a = 1;\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/b.ts", .data = "const b = 2;\n" });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n");
    defer global.deinit();

    var resolver = test_fixture.resolver(null, &global);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    const first = (try cache.acquire(project.arena.allocator(), try project.path("proj/src/a.ts"))).?;
    const second = (try cache.acquire(project.arena.allocator(), try project.path("proj/src/b.ts"))).?;

    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(first.ctx, second.ctx);
    try std.testing.expectEqualStrings(test_fixture.kata_ident, test_fixture.ruleSource(&first.ctx.rule_set, .ts, "local").?);
}

test "cache: distinct projects get their own contexts" {
    const test_fixture = @import("../test_fixture.zig");

    const kata_one =
        \\rule one {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "one" }
        \\}
    ;
    const kata_two =
        \\rule two {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "two" }
        \\}
    ;

    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "one/.kata/rules/ts");
    try project.tmp.dir.createDirPath(io, "two/.kata/rules/ts");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "one/.kata/rules/ts/rule-one.kata", .data = kata_one });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "two/.kata/rules/ts/rule-two.kata", .data = kata_two });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "one/a.ts", .data = "const a = 1;\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "two/b.ts", .data = "const b = 2;\n" });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    rule-one:\n    rule-two:\n");
    defer global.deinit();

    var resolver = test_fixture.resolver(null, &global);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    const one = (try cache.acquire(project.arena.allocator(), try project.path("one/a.ts"))).?;
    const two = (try cache.acquire(project.arena.allocator(), try project.path("two/b.ts"))).?;

    try std.testing.expect(one != two);
    try std.testing.expectEqualStrings(kata_one, test_fixture.ruleSource(&one.ctx.rule_set, .ts, "rule-one").?);
    try std.testing.expectEqual(@as(?[]const u8, null), test_fixture.ruleSource(&one.ctx.rule_set, .ts, "rule-two"));
    try std.testing.expectEqualStrings(kata_two, test_fixture.ruleSource(&two.ctx.rule_set, .ts, "rule-two").?);
}

test "cache: unchanged project keeps serving the cached context" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/local.kata", .data = test_fixture.kata_ident });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/a.ts", .data = "const a = 1;\n" });

    var resolver = test_fixture.resolver(null, null);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    const first = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    const first_ctx = first.ctx;
    const second = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(first_ctx, second.ctx);
}

test "cache: edited rule file rebuilds the project context" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/local.kata", .data = test_fixture.kata_local_old });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/a.ts", .data = "const a = 1;\n" });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    local:\n");
    defer global.deinit();

    var resolver = test_fixture.resolver(null, &global);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    const first = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqualStrings(test_fixture.kata_local_old, test_fixture.ruleSource(&first.ctx.rule_set, .ts, "local").?);

    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/local.kata", .data = test_fixture.kata_local_new });

    const second = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqualStrings(test_fixture.kata_local_new, test_fixture.ruleSource(&second.ctx.rule_set, .ts, "local").?);
}

test "cache: added rule file rebuilds the project context" {
    const test_fixture = @import("../test_fixture.zig");

    const kata_one =
        \\rule one {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "one" }
        \\}
    ;
    const kata_two =
        \\rule two {
        \\  lang ts
        \\  match identifier @match
        \\  emit @match { message "two" }
        \\}
    ;

    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata/rules/ts");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/one.kata", .data = kata_one });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/a.ts", .data = "const a = 1;\n" });

    var global = try test_fixture.parseGlobal("rules:\n  ts:\n    one:\n    two:\n");
    defer global.deinit();

    var resolver = test_fixture.resolver(null, &global);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    const first = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqual(@as(?[]const u8, null), test_fixture.ruleSource(&first.ctx.rule_set, .ts, "two"));

    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules/ts/two.kata", .data = kata_two });

    const second = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqualStrings(kata_two, test_fixture.ruleSource(&second.ctx.rule_set, .ts, "two").?);
}

test "cache: deleted rules yaml rebuilds and drops project config" {
    const test_fixture = @import("../test_fixture.zig");

    const io = std.testing.io;
    const project = try test_fixture.TmpProject.init();
    defer project.deinit();

    try project.tmp.dir.createDirPath(io, "proj/.kata");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/.kata/rules.yaml", .data = "warn-on-existing-errors: true\n" });
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/a.ts", .data = "const a = 1;\n" });

    var resolver = test_fixture.resolver(null, null);
    var cache = Cache.init(std.testing.allocator, &resolver);
    defer cache.deinit();

    const first = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqual(true, first.ctx.resolved.warn_on_existing_errors);

    try project.tmp.dir.deleteFile(io, "proj/.kata/rules.yaml");

    const second = (try cache.acquire(project.arena.allocator(), try project.path("proj/a.ts"))).?;
    try std.testing.expectEqual(false, second.ctx.resolved.warn_on_existing_errors);
}
