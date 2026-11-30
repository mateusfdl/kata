const std = @import("std");

pub fn Type(
    comptime T: type,
    comptime lessThan: fn (T, T) bool,
) type {
    return struct {
        pub fn upperBound(items: []const T, key: T) usize {
            assertSorted(items);

            var low: usize = 0;
            var high = items.len;
            while (low < high) {
                const middle = low + (high - low) / 2;
                if (!lessThan(key, items[middle])) {
                    low = middle + 1;
                } else {
                    high = middle;
                }
            }

            return low;
        }

        pub fn contains(items: []const T, key: T) bool {
            const end = upperBound(items, key);

            return end > 0 and equivalent(items[end - 1], key);
        }

        pub fn sortUnique(items: []T) []T {
            std.sort.pdq(T, items, {}, order);
            if (items.len < 2) return items;

            var unique: usize = 1;
            for (items[1..]) |item| {
                if (equivalent(items[unique - 1], item)) continue;
                items[unique] = item;
                unique += 1;
            }

            return items[0..unique];
        }

        fn assertSorted(items: []const T) void {
            if (items.len < 2) return;
            for (items[1..], 1..) |item, index| {
                std.debug.assert(!lessThan(item, items[index - 1]));
            }
        }

        fn equivalent(a: T, b: T) bool {
            return !lessThan(a, b) and !lessThan(b, a);
        }

        fn order(_: void, a: T, b: T) bool {
            return lessThan(a, b);
        }
    };
}

test "upperBound returns the index after equal values" {
    const lessThanU16 = @import("tests/shared/utils.zig").lessThanU16;
    const U16Slice = Type(u16, lessThanU16);

    const values = [_]u16{ 2, 4, 4, 7 };

    try std.testing.expectEqual(@as(usize, 0), U16Slice.upperBound(&values, 1));
    try std.testing.expectEqual(@as(usize, 3), U16Slice.upperBound(&values, 4));
    try std.testing.expectEqual(@as(usize, 4), U16Slice.upperBound(&values, 9));
}

test "contains searches a sorted slice" {
    const lessThanU16 = @import("tests/shared/utils.zig").lessThanU16;
    const U16Slice = Type(u16, lessThanU16);

    const values = [_]u16{ 2, 4, 7 };

    try std.testing.expectEqual(true, U16Slice.contains(&values, 4));
    try std.testing.expectEqual(false, U16Slice.contains(&values, 5));
    try std.testing.expectEqual(false, U16Slice.contains(&.{}, 5));
}

test "sortUnique sorts in place and removes equivalent values" {
    const lessThanU16 = @import("tests/shared/utils.zig").lessThanU16;
    const U16Slice = Type(u16, lessThanU16);

    var values = [_]u16{ 7, 2, 4, 2, 7, 3 };

    const unique = U16Slice.sortUnique(&values);
    try std.testing.expectEqualSlices(u16, &.{ 2, 3, 4, 7 }, unique);
}
