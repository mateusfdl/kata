const std = @import("std");

pub fn Type(
    comptime Key: type,
    comptime Value: type,
    comptime Context: type,
) type {
    return struct {
        keys: []const Key,
        offsets: []const usize,
        values: []const Value,
        groups: Map,
        context: Context,

        const Self = @This();
        const Map = std.HashMapUnmanaged(Key, usize, Context, 80);

        pub const Entry = struct {
            key: Key,
            value: Value,
        };

        pub fn build(
            arena: std.mem.Allocator,
            entries: []const Entry,
            context: Context,
        ) std.mem.Allocator.Error!Self {
            var groups: Map = .empty;
            var keys: std.ArrayList(Key) = .empty;
            var counts: std.ArrayList(usize) = .empty;

            for (entries) |entry| {
                const gop = try groups.getOrPutContext(arena, entry.key, context);
                if (!gop.found_existing) {
                    gop.value_ptr.* = keys.items.len;

                    try keys.append(arena, entry.key);
                    try counts.append(arena, 0);
                }

                counts.items[gop.value_ptr.*] += 1;
            }

            const offsets = try arena.alloc(usize, keys.items.len + 1);
            offsets[0] = 0;

            for (counts.items, 0..) |count, index| {
                offsets[index + 1] = offsets[index] + count;
            }

            const cursors = try arena.dupe(usize, offsets[0..keys.items.len]);
            const values = try arena.alloc(Value, entries.len);

            for (entries) |entry| {
                const group = groups.getContext(entry.key, context);
                std.debug.assert(group != null);

                const group_index = group.?;

                values[cursors[group_index]] = entry.value;
                cursors[group_index] += 1;
            }

            return .{
                .keys = try keys.toOwnedSlice(arena),
                .offsets = offsets,
                .values = values,
                .groups = groups,
                .context = context,
            };
        }

        pub fn groupCount(self: Self) usize {
            return self.keys.len;
        }

        pub fn indexOf(self: Self, key: Key) ?usize {
            return self.groups.getContext(key, self.context);
        }

        pub fn getByIndex(self: Self, index: usize) []const Value {
            std.debug.assert(index < self.groupCount());
            return self.values[self.offsets[index]..self.offsets[index + 1]];
        }

        pub fn get(self: Self, key: Key) []const Value {
            const index = self.indexOf(key) orelse return &.{};

            return self.getByIndex(index);
        }
    };
}

test "group index keeps first key and value input order" {
    const StringGroups = Type([]const u8, u16, std.hash_map.StringContext);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const index = try StringGroups.build(arena.allocator(), &.{
        .{ .key = "beta", .value = 2 },
        .{ .key = "alpha", .value = 1 },
        .{ .key = "beta", .value = 4 },
        .{ .key = "alpha", .value = 3 },
    }, .{});

    try std.testing.expectEqual(@as(usize, 2), index.groupCount());
    try std.testing.expectEqualStrings("beta", index.keys[0]);
    try std.testing.expectEqualStrings("alpha", index.keys[1]);
    try std.testing.expectEqualSlices(u16, &.{ 2, 4 }, index.get("beta"));
    try std.testing.expectEqualSlices(u16, &.{ 1, 3 }, index.get("alpha"));
}

test "group index compares the full exact key" {
    const StringGroups = Type([]const u8, u16, std.hash_map.StringContext);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const index = try StringGroups.build(arena.allocator(), &.{
        .{ .key = "rule", .value = 1 },
        .{ .key = "rule-extra", .value = 2 },
    }, .{});

    try std.testing.expectEqualSlices(u16, &.{1}, index.get("rule"));
    try std.testing.expectEqualSlices(u16, &.{2}, index.get("rule-extra"));
    try std.testing.expectEqualSlices(u16, &.{}, index.get("missing"));
}
