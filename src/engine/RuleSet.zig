const std = @import("std");

const language = @import("language.zig");
const rule = @import("rule.zig");

pub const Source = rule.Source;

pub const Warning = struct {
    source: ?Source = null,
    lang: ?language.Name,
    id: []const u8,
};

pub const RuleSet = struct {
    allocator: std.mem.Allocator,
    by_lang: std.EnumArray(language.Name, std.ArrayList(rule.RawRule)) = .initFill(.empty),
    project: std.ArrayList(rule.RawRule) = .empty,
    warnings: std.ArrayList(Warning) = .empty,

    pub fn deinit(self: *RuleSet) void {
        var it = self.by_lang.iterator();

        while (it.next()) |entry| {
            entry.value.deinit(self.allocator);
        }

        self.project.deinit(self.allocator);
        self.warnings.deinit(self.allocator);
    }

    pub fn get(self: *const RuleSet, name: language.Name) []const rule.RawRule {
        return self.by_lang.getPtrConst(name).items;
    }

    pub fn projectRaws(self: *const RuleSet) []const rule.RawRule {
        return self.project.items;
    }

    pub fn upsertProject(self: *RuleSet, r: rule.RawRule, source: Source) !void {
        var entry = r;
        entry.origin = source;

        for (self.project.items, 0..) |existing, idx| {
            if (std.mem.eql(u8, existing.id, entry.id)) {
                if (existing.origin == source) {
                    try self.warnings.append(self.allocator, .{
                        .source = source,
                        .lang = null,
                        .id = entry.id,
                    });
                }
                self.project.items[idx] = entry;

                return;
            }
        }

        try self.project.append(self.allocator, entry);
    }

    pub fn append(self: *RuleSet, name: language.Name, r: rule.RawRule) !void {
        try self.by_lang.getPtr(name).append(self.allocator, r);
    }

    pub fn upsert(self: *RuleSet, name: language.Name, r: rule.RawRule, source: Source) !void {
        var entry = r;
        entry.origin = source;
        const list = self.by_lang.getPtr(name);

        for (list.items, 0..) |existing, idx| {
            if (std.mem.eql(u8, existing.id, entry.id)) {
                if (existing.origin == source) {
                    try self.warnings.append(self.allocator, .{
                        .source = source,
                        .lang = name,
                        .id = entry.id,
                    });
                }

                list.items[idx] = entry;

                return;
            }
        }

        try list.append(self.allocator, entry);
    }
};

test "upsert: first insertion appends without warning" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsert(.ts, .{ .id = "no-any", .source = "((x) @match)" }, .embedded);

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqualStrings("no-any", set.get(.ts)[0].id);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "upsert: same-tier collision replaces in place and emits one warning" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsert(.ts, .{ .id = "no-any", .source = "((first) @match)" }, .user);
    try set.upsert(.ts, .{ .id = "no-any", .source = "((second) @match)" }, .user);

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqualStrings("((second) @match)", set.get(.ts)[0].source);

    try std.testing.expectEqual(@as(usize, 1), set.warnings.items.len);
    const w = set.warnings.items[0];
    try std.testing.expectEqual(Source.user, w.source);
    try std.testing.expectEqual(language.Name.ts, w.lang);
    try std.testing.expectEqualStrings("no-any", w.id);
}

test "upsert: cross-tier override replaces and stays silent" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsert(.ts, .{ .id = "no-any", .source = "rule no-any { a }" }, .embedded);
    try set.upsert(.ts, .{ .id = "no-any", .source = "rule no-any { b }" }, .user);

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqualStrings("rule no-any { b }", set.get(.ts)[0].source);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "upsert: user overrides embedded, then project overrides user, silently" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsert(.ts, .{ .id = "no-any", .source = "1" }, .embedded);
    try set.upsert(.ts, .{ .id = "no-any", .source = "2" }, .user);
    try set.upsert(.ts, .{ .id = "no-any", .source = "3" }, .project);

    try std.testing.expectEqual(@as(usize, 1), set.get(.ts).len);
    try std.testing.expectEqualStrings("3", set.get(.ts)[0].source);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "upsert: different ids in same language coexist" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsert(.ts, .{ .id = "no-any", .source = "a" }, .embedded);
    try set.upsert(.ts, .{ .id = "no-console", .source = "b" }, .embedded);

    try std.testing.expectEqual(@as(usize, 2), set.get(.ts).len);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}

test "upsertProject: same-tier collision warns with the project scope" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsertProject(.{ .id = "isolation", .source = "1" }, .user);
    try set.upsertProject(.{ .id = "isolation", .source = "2" }, .user);

    try std.testing.expectEqual(@as(usize, 1), set.projectRaws().len);
    try std.testing.expectEqualStrings("2", set.projectRaws()[0].source);
    try std.testing.expectEqual(@as(usize, 1), set.warnings.items.len);
    try std.testing.expectEqual(@as(?language.Name, null), set.warnings.items[0].lang);
    try std.testing.expectEqualStrings("isolation", set.warnings.items[0].id);
}

test "upsertProject: project tier overrides user tier silently" {
    var set: RuleSet = .{ .allocator = std.testing.allocator };
    defer set.deinit();

    try set.upsertProject(.{ .id = "isolation", .source = "1" }, .user);
    try set.upsertProject(.{ .id = "isolation", .source = "2" }, .project);

    try std.testing.expectEqual(@as(usize, 1), set.projectRaws().len);
    try std.testing.expectEqualStrings("2", set.projectRaws()[0].source);
    try std.testing.expectEqual(@as(usize, 0), set.warnings.items.len);
}
