const std = @import("std");

pub const IntervalItem = struct {
    pub const Range = @import("../../interval.zig").Type(u32, .half_open);

    name: []const u8,
    range: Range,

    pub fn rangeOf(item: IntervalItem) Range {
        return item.range;
    }
};

pub const TwoPerGroup = struct {
    pub const Item = struct {
        group: []const u8,
        value: u16,
        overflow: bool = false,
    };

    pub fn key(_: TwoPerGroup, item: Item) []const u8 {
        return item.group;
    }

    pub fn cap(_: TwoPerGroup, _: []const u8) usize {
        return 2;
    }

    pub fn overflow(_: TwoPerGroup, _: std.mem.Allocator, first: Item, total: usize, shown: usize) !Item {
        return .{
            .group = first.group,
            .value = @intCast(total * 10 + shown),
            .overflow = true,
        };
    }
};

pub fn lessThanU16(a: u16, b: u16) bool {
    return a < b;
}
