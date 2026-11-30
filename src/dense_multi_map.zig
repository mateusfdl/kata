const std = @import("std");
const TableMemory = @import("table_memory.zig").TableMemory;

pub fn DenseMultiMapType(comptime Value: type) type {
    return struct {
        offsets: []const usize,
        values: []const Value,

        const Self = @This();

        pub const Entry = struct {
            key: usize,
            value: Value,
        };

        pub const BuildError = error{KeyOutOfRange} || std.mem.Allocator.Error;
        pub const empty: Self = .{ .offsets = &.{0}, .values = &.{} };

        pub fn build(
            memory: *TableMemory,
            key_count: usize,
            entries: []const Entry,
        ) BuildError!Self {
            std.debug.assert(key_count < std.math.maxInt(usize));

            const counts = try memory.scratch().alloc(usize, key_count);

            @memset(counts, 0);

            for (entries) |entry| {
                if (entry.key >= key_count) return error.KeyOutOfRange;

                std.debug.assert(entry.key < key_count);

                counts[entry.key] += 1;
            }

            const offsets = try memory.output().alloc(usize, key_count + 1);
            errdefer memory.output().free(offsets);

            offsets[0] = 0;
            for (counts, 0..) |count, key| {
                offsets[key + 1] = offsets[key] + count;

                std.debug.assert(offsets[key] <= offsets[key + 1]);
                std.debug.assert(offsets[key + 1] <= entries.len);
            }

            std.debug.assert(offsets[key_count] == entries.len);

            const cursors = try memory.scratch().dupe(usize, offsets[0..key_count]);

            const values = try memory.output().alloc(Value, entries.len);
            for (entries) |entry| {
                std.debug.assert(cursors[entry.key] < offsets[entry.key + 1]);
                std.debug.assert(cursors[entry.key] < values.len);

                values[cursors[entry.key]] = entry.value;
                cursors[entry.key] += 1;
            }

            for (cursors, 0..) |cursor, key| {
                std.debug.assert(cursor == offsets[key + 1]);
            }

            return .{ .offsets = offsets, .values = values };
        }

        pub fn keyCount(self: Self) usize {
            return self.offsets.len - 1;
        }

        pub fn get(self: Self, key: usize) []const Value {
            if (key >= self.keyCount()) return &.{};

            return self.values[self.offsets[key]..self.offsets[key + 1]];
        }
    };
}

test "DenseMultiMap empty has no keys or values" {
    const DenseMultiMap = DenseMultiMapType(usize);

    const map: DenseMultiMap = .empty;

    try std.testing.expectEqual(@as(usize, 0), map.keyCount());
    try std.testing.expectEqualSlices(usize, &.{}, map.get(0));
}

test "DenseMultiMap stores each key values in input order" {
    const DenseMultiMap = DenseMultiMapType(usize);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var memory = TableMemory.init(arena.allocator(), std.testing.allocator);
    defer memory.deinit();

    const map = try DenseMultiMap.build(
        &memory,
        4,
        &.{
            .{ .key = 2, .value = 8 },
            .{ .key = 1, .value = 3 },
            .{ .key = 2, .value = 5 },
        },
    );

    try std.testing.expectEqual(@as(usize, 4), map.keyCount());
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 1, 3, 3 }, map.offsets);
    try std.testing.expectEqualSlices(usize, &.{ 3, 8, 5 }, map.values);
    try std.testing.expectEqualSlices(usize, &.{}, map.get(0));
    try std.testing.expectEqualSlices(usize, &.{3}, map.get(1));
    try std.testing.expectEqualSlices(usize, &.{ 8, 5 }, map.get(2));
    try std.testing.expectEqualSlices(usize, &.{}, map.get(4));
}

test "DenseMultiMap rejects a key outside the dense range" {
    const DenseMultiMap = DenseMultiMapType(usize);

    var memory = TableMemory.init(std.testing.allocator, std.testing.allocator);
    defer memory.deinit();

    try std.testing.expectError(
        error.KeyOutOfRange,
        DenseMultiMap.build(
            &memory,
            2,
            &.{.{ .key = 2, .value = 9 }},
        ),
    );
}
