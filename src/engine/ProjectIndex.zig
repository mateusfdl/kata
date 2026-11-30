const std = @import("std");

const facts = @import("facts.zig");
const fact_schema = @import("fact_schema.zig");

pub const ProjectIndex = struct {
    allocator: std.mem.Allocator,
    files: std.StringHashMapUnmanaged(facts.FileFacts) = .empty,
    generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) ProjectIndex {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ProjectIndex) void {
        var it = self.files.valueIterator();
        while (it.next()) |file_facts| file_facts.deinit();

        self.files.deinit(self.allocator);
    }

    pub fn put(self: *ProjectIndex, file_facts: facts.FileFacts) !void {
        var owned = file_facts;
        errdefer owned.deinit();
        const gop = try self.files.getOrPut(self.allocator, owned.path);

        if (gop.found_existing) {
            // The existing key borrows the old facts arena. Replace both key
            // and value before destroying that arena, or the map retains a
            // dangling key even though its hash is unchanged.
            var old = gop.value_ptr.*;
            const changed = !fact_schema.fileFactsEql(&old, &owned);
            gop.key_ptr.* = owned.path;
            gop.value_ptr.* = owned;

            old.deinit();
            if (changed) self.generation += 1;

            return;
        }

        gop.key_ptr.* = owned.path;
        gop.value_ptr.* = owned;
        self.generation += 1;
    }

    pub fn get(self: *const ProjectIndex, path: []const u8) ?*const facts.FileFacts {
        return self.files.getPtr(path);
    }

    pub fn fileIterator(self: *const ProjectIndex) std.StringHashMapUnmanaged(facts.FileFacts).ValueIterator {
        return self.files.valueIterator();
    }

    pub fn scan(self: *const ProjectIndex, kind: fact_schema.FactKind, sink: anytype) std.mem.Allocator.Error!fact_schema.VisitControl {
        var it = self.files.valueIterator();
        while (it.next()) |file| {
            if (try fact_schema.visitFacts(file, kind, sink) == .stop) return .stop;
        }

        return .continue_scan;
    }

    pub fn remove(self: *ProjectIndex, path: []const u8) bool {
        // fetchRemove detaches the borrowed key before deinit frees the facts
        // arena that owns both the key bytes and all indexed values.
        var removed = self.files.fetchRemove(path) orelse return false;
        removed.value.deinit();
        self.generation += 1;

        return true;
    }
};

test "facts: project index generation tracks fact changes" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    try std.testing.expectEqual(@as(u64, 0), index.generation);
    try index.put(try engine.extractFacts(gpa, "class A {}", .ts, "src/a.ts"));
    try std.testing.expectEqual(@as(u64, 1), index.generation);
    try index.put(try engine.extractFacts(gpa, "class A {}", .ts, "src/a.ts"));
    try std.testing.expectEqual(@as(u64, 1), index.generation);
    try index.put(try engine.extractFacts(gpa, "class B {}", .ts, "src/a.ts"));
    try std.testing.expectEqual(@as(u64, 2), index.generation);
    try std.testing.expectEqual(true, index.remove("src/a.ts"));
    try std.testing.expectEqual(@as(u64, 3), index.generation);
}

test "facts: project index replaces entries by path" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    try index.put(try engine.extractFacts(gpa, "class A {}", .ts, "src/a.ts"));
    try index.put(try engine.extractFacts(gpa, "class B {}", .ts, "src/a.ts"));
    try index.put(try engine.extractFacts(gpa, "class C {}", .ts, "src/c.ts"));

    const a = index.get("src/a.ts").?;
    try std.testing.expectEqual(@as(usize, 1), a.classes.len);
    try std.testing.expectEqualStrings("B", a.classes[0].name);
    const c = index.get("src/c.ts").?;
    try std.testing.expectEqualStrings("C", c.classes[0].name);
    try std.testing.expectEqual(@as(?*const facts.FileFacts, null), index.get("src/missing.ts"));
}

test "facts: project index removes an existing entry" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    try index.put(try engine.extractFacts(gpa, "class A {}", .ts, "src/a.ts"));

    try std.testing.expectEqual(true, index.remove("src/a.ts"));
    try std.testing.expectEqual(@as(?*const facts.FileFacts, null), index.get("src/a.ts"));
}

test "facts: project index reports a missing removal" {
    const gpa = std.testing.allocator;
    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    try std.testing.expectEqual(false, index.remove("src/missing.ts"));
}

test "facts: project index reinserts an entry after removal" {
    const initEngine = @import("engine-test").project.initEngine;
    const RuleSet = @import("RuleSet.zig").RuleSet;

    const gpa = std.testing.allocator;
    var rule_set: RuleSet = .{ .allocator = gpa };
    defer rule_set.deinit();
    var engine = initEngine(&rule_set, &.{});
    defer engine.deinit();

    var index = ProjectIndex.init(gpa);
    defer index.deinit();

    try index.put(try engine.extractFacts(gpa, "class A {}", .ts, "src/a.ts"));
    try std.testing.expectEqual(true, index.remove("src/a.ts"));
    try index.put(try engine.extractFacts(gpa, "class B {}", .ts, "src/a.ts"));

    const file = index.get("src/a.ts").?;
    try std.testing.expectEqual(@as(usize, 1), file.classes.len);
    try std.testing.expectEqualStrings("B", file.classes[0].name);
}
