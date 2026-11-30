const std = @import("std");

const dense_multi_map = @import("shared").dense_multi_map;
const query = @import("query.zig");
const root_kind_set = @import("root_kind_set.zig");
const rule = @import("rule.zig");
const TableMemory = @import("shared").table_memory.TableMemory;

const DenseMultiMap = dense_multi_map.DenseMultiMapType(usize);

pub const Error = root_kind_set.Error || DenseMultiMap.BuildError;

pub const PatternIndex = struct {
    map: DenseMultiMap,

    pub const empty: PatternIndex = .{ .map = .empty };

    pub fn build(
        arena: std.mem.Allocator,
        allocator: std.mem.Allocator,
        patterns: []const query.Pattern,
        kind_count: u16,
    ) Error!PatternIndex {
        var memory = TableMemory.init(arena, allocator);
        defer memory.deinit();

        return buildWithMemory(&memory, patterns, kind_count);
    }

    pub fn buildWithMemory(
        memory: *TableMemory,
        patterns: []const query.Pattern,
        kind_count: u16,
    ) Error!PatternIndex {
        const scratch = memory.scratch();
        var entries: std.ArrayList(DenseMultiMap.Entry) = .empty;
        for (patterns, 0..) |*pattern, pattern_index| {
            std.debug.assert(pattern_index < patterns.len);
            const kinds = try root_kind_set.derive(scratch, pattern);

            for (kinds) |kind| {
                if (kind >= kind_count) return error.KeyOutOfRange;
                std.debug.assert(kind < kind_count);

                try entries.append(scratch, .{
                    .key = kind,
                    .value = pattern_index,
                });
            }
        }

        return .{ .map = try DenseMultiMap.build(memory, kind_count, entries.items) };
    }

    pub fn get(self: PatternIndex, kind: u16) []const usize {
        return self.map.get(kind);
    }
};

pub const Table = struct {
    map: DenseMultiMap,

    pub const empty: Table = .{ .map = .empty };

    pub fn build(
        arena: std.mem.Allocator,
        allocator: std.mem.Allocator,
        patterns: []const rule.CompiledPattern,
        kind_count: u16,
    ) Error!Table {
        var memory = TableMemory.init(arena, allocator);
        defer memory.deinit();
        return buildWithMemory(&memory, patterns, kind_count);
    }

    pub fn buildWithMemory(
        memory: *TableMemory,
        patterns: []const rule.CompiledPattern,
        kind_count: u16,
    ) Error!Table {
        const scratch = memory.scratch();
        const pattern_indexes = try scratch.alloc(usize, patterns.len);
        for (pattern_indexes, 0..) |*pattern_index, index| pattern_index.* = index;

        // dense buckets preserve insertion order. sort pattern indexes once so
        // each node dispatches by rule id, independent of source configuration
        // order, while duplicate ids retain compile order.
        std.sort.pdq(usize, pattern_indexes, patterns, patternBefore);

        var entries: std.ArrayList(DenseMultiMap.Entry) = .empty;
        for (pattern_indexes) |pattern_index| {
            std.debug.assert(pattern_index < patterns.len);
            const cp = patterns[pattern_index];
            const kinds = try root_kind_set.derive(scratch, &cp.pattern);
            for (kinds) |kind| {
                if (kind >= kind_count) return error.KeyOutOfRange;

                std.debug.assert(kind < kind_count);

                try entries.append(scratch, .{
                    .key = kind,
                    .value = pattern_index,
                });
            }
        }

        return .{ .map = try DenseMultiMap.build(memory, kind_count, entries.items) };
    }

    pub fn keyCount(self: Table) usize {
        return self.map.keyCount();
    }

    pub fn get(self: Table, kind: u16) []const usize {
        return self.map.get(kind);
    }
};

fn patternBefore(patterns: []const rule.CompiledPattern, a: usize, b: usize) bool {
    std.debug.assert(a < patterns.len);
    std.debug.assert(b < patterns.len);

    return switch (std.mem.order(u8, patterns[a].meta.rule_id, patterns[b].meta.rule_id)) {
        .lt => true,
        .gt => false,
        .eq => a < b,
    };
}

test "Table.build orders a shared slot by rule id" {
    const compiledPattern = @import("engine-test").dispatch.compiledPattern;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var memory = TableMemory.init(a, std.testing.allocator);
    defer memory.deinit();

    const patterns = [_]rule.CompiledPattern{
        try compiledPattern(a, "b-rule", .{ .symbol = 7 }),
        try compiledPattern(a, "a-rule", .{ .symbol = 7 }),
    };

    const table = try Table.buildWithMemory(&memory, &patterns, 10);

    try std.testing.expectEqual(@as(usize, 10), table.keyCount());
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, table.get(7));
    try std.testing.expectEqualSlices(usize, &.{}, table.get(0));
    try std.testing.expectEqualSlices(usize, &.{}, table.get(3));
}

test "Table.build registers a supertype set in every member slot" {
    const compiledPattern = @import("engine-test").dispatch.compiledPattern;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var memory = TableMemory.init(a, std.testing.allocator);
    defer memory.deinit();

    const patterns = [_]rule.CompiledPattern{
        try compiledPattern(a, "super-rule", .{ .symbols = &.{ 3, 5 } }),
    };

    const table = try Table.buildWithMemory(&memory, &patterns, 6);

    try std.testing.expectEqualSlices(usize, &.{0}, table.get(3));
    try std.testing.expectEqualSlices(usize, &.{0}, table.get(5));
    try std.testing.expectEqualSlices(usize, &.{}, table.get(4));
}

test "Table.build registers an alternation in each branch slot" {
    const compiledPattern = @import("engine-test").dispatch.compiledPattern;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var memory = TableMemory.init(a, std.testing.allocator);
    defer memory.deinit();

    const patterns = [_]rule.CompiledPattern{
        try compiledPattern(a, "alt-rule", .{ .alternation = &.{
            .{ .kind = .{ .symbol = 2 } },
            .{ .kind = .{ .symbol = 9 } },
        } }),
    };

    const table = try Table.buildWithMemory(&memory, &patterns, 12);

    try std.testing.expectEqualSlices(usize, &.{0}, table.get(2));
    try std.testing.expectEqualSlices(usize, &.{0}, table.get(9));
}

test "PatternIndex dispatches only eligible patterns in static order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var memory = TableMemory.init(arena.allocator(), std.testing.allocator);
    defer memory.deinit();

    const patterns = [_]query.Pattern{
        .{ .kind = .{ .symbol = 3 } },
        .{ .kind = .{ .symbol = 7 } },
        .{ .kind = .{ .alternation = &.{
            .{ .kind = .{ .symbol = 3 } },
            .{ .kind = .{ .symbol = 5 } },
        } } },
    };
    const index = try PatternIndex.buildWithMemory(
        &memory,
        &patterns,
        8,
    );

    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, index.get(3));
    try std.testing.expectEqualSlices(usize, &.{2}, index.get(5));
    try std.testing.expectEqualSlices(usize, &.{1}, index.get(7));
    try std.testing.expectEqualSlices(usize, &.{}, index.get(4));
}

test "PatternIndex supports more than u16 pattern indexes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var memory = TableMemory.init(arena.allocator(), std.testing.allocator);
    defer memory.deinit();

    const pattern_count: usize = @as(usize, std.math.maxInt(u16)) + 2;
    const patterns = try arena.allocator().alloc(query.Pattern, pattern_count);
    for (patterns) |*pattern| pattern.* = .{ .kind = .{ .symbol = 1 } };

    const index = try PatternIndex.buildWithMemory(&memory, patterns, 2);

    try std.testing.expectEqual(@as(usize, pattern_count), index.get(1).len);
    for (index.get(1), 0..) |pattern_index, expected| {
        try std.testing.expectEqual(expected, pattern_index);
    }
}

test "Table.build propagates an underivable pattern" {
    const compiledPattern = @import("engine-test").dispatch.compiledPattern;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var memory = TableMemory.init(a, std.testing.allocator);
    defer memory.deinit();

    const patterns = [_]rule.CompiledPattern{
        try compiledPattern(a, "broken", .{ .alternation = &.{} }),
    };

    try std.testing.expectError(error.EmptyRootKinds, Table.buildWithMemory(&memory, &patterns, 4));
}
