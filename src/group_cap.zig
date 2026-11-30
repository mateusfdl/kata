const std = @import("std");

const group_index = @import("group_index.zig");

pub fn Type(
    comptime Item: type,
    comptime Key: type,
    comptime Context: type,
    comptime Callbacks: type,
) type {
    return struct {
        const Groups = group_index.Type(Key, Item, Context);

        pub fn apply(
            arena: std.mem.Allocator,
            items: []const Item,
            context: Context,
            callbacks: Callbacks,
            overflow_shown: usize,
        ) ![]Item {
            if (overflow_shown == 0) {
                return error.InvalidOverflowShown;
            }

            const entries = try arena.alloc(Groups.Entry, items.len);

            for (items, entries) |item, *entry| {
                entry.* = .{
                    .key = callbacks.key(item),
                    .value = item,
                };
            }

            const groups = try Groups.build(arena, entries, context);
            const shown = try arena.alloc(usize, groups.groupCount());

            @memset(shown, 0);

            var out: std.ArrayList(Item) = .empty;
            for (items) |item| {
                const key = callbacks.key(item);
                const group_number = groups.indexOf(key);

                std.debug.assert(group_number != null);

                const index = group_number.?;
                const group = groups.getByIndex(index);
                const total = group.len;

                std.debug.assert(shown[index] <= total);

                const cap = callbacks.cap(key);
                if (cap == 0 or total <= cap) {
                    try out.append(arena, item);

                    continue;
                }

                const show = @min(overflow_shown, total);
                if (shown[index] >= show) continue;

                shown[index] += 1;

                std.debug.assert(shown[index] <= total);
                try out.append(arena, item);

                if (shown[index] == show) {
                    try out.append(arena, try callbacks.overflow(arena, group[0], total, show));
                }
            }

            return out.toOwnedSlice(arena);
        }
    };
}

test "group cap keeps interleaved groups in input order" {
    const TwoPerGroup = @import("tests/shared/utils.zig").TwoPerGroup;
    const Cap = Type(TwoPerGroup.Item, []const u8, std.hash_map.StringContext, TwoPerGroup);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const out = try Cap.apply(arena.allocator(), &.{
        .{ .group = "alpha", .value = 1 },
        .{ .group = "beta", .value = 2 },
        .{ .group = "alpha", .value = 3 },
        .{ .group = "beta", .value = 4 },
        .{ .group = "alpha", .value = 5 },
        .{ .group = "alpha", .value = 6 },
    }, .{}, .{}, 2);

    try std.testing.expectEqual(@as(usize, 5), out.len);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 42, 4 }, &.{
        out[0].value,
        out[1].value,
        out[2].value,
        out[3].value,
        out[4].value,
    });
    try std.testing.expectEqual(false, out[0].overflow);
    try std.testing.expectEqual(false, out[1].overflow);
    try std.testing.expectEqual(false, out[2].overflow);
    try std.testing.expectEqual(true, out[3].overflow);
    try std.testing.expectEqual(false, out[4].overflow);
}

test "group cap compares complete exact keys" {
    const TwoPerGroup = @import("tests/shared/utils.zig").TwoPerGroup;
    const Cap = Type(TwoPerGroup.Item, []const u8, std.hash_map.StringContext, TwoPerGroup);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const out = try Cap.apply(arena.allocator(), &.{
        .{ .group = "rule", .value = 1 },
        .{ .group = "rule-extra", .value = 2 },
        .{ .group = "rule", .value = 3 },
        .{ .group = "rule-extra", .value = 4 },
    }, .{}, .{}, 2);

    try std.testing.expectEqual(@as(usize, 4), out.len);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 4 }, &.{
        out[0].value,
        out[1].value,
        out[2].value,
        out[3].value,
    });
}

test "group cap rejects a zero overflow display count" {
    const TwoPerGroup = @import("tests/shared/utils.zig").TwoPerGroup;
    const Cap = Type(TwoPerGroup.Item, []const u8, std.hash_map.StringContext, TwoPerGroup);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.InvalidOverflowShown,
        Cap.apply(arena.allocator(), &.{
            .{ .group = "rule", .value = 1 },
            .{ .group = "rule", .value = 2 },
            .{ .group = "rule", .value = 3 },
        }, .{}, .{}, 0),
    );
}
