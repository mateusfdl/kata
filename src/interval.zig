const std = @import("std");

pub const Semantics = enum {
    closed,
    half_open,
};

pub fn Type(comptime T: type, comptime semantics: Semantics) type {
    return struct {
        start: T,
        end: T,

        const Self = @This();

        pub fn init(start: T, end: T) Self {
            std.debug.assert(start <= end);
            return .{ .start = start, .end = end };
        }

        pub fn contains(self: Self, point: T) bool {
            return switch (semantics) {
                .closed => self.start <= point and point <= self.end,
                .half_open => self.start <= point and point < self.end,
            };
        }

        pub fn containsInterval(self: Self, other: Self) bool {
            return self.start <= other.start and other.end <= self.end;
        }

        pub fn strictlyContains(self: Self, other: Self) bool {
            return self.containsInterval(other) and !self.eql(other);
        }

        pub fn endsBefore(self: Self, other: Self) bool {
            return switch (semantics) {
                .closed => self.end < other.start,
                .half_open => self.end <= other.start,
            };
        }

        pub fn eql(self: Self, other: Self) bool {
            return self.start == other.start and self.end == other.end;
        }
    };
}

test "closed interval contains both endpoints" {
    const Closed = Type(u32, .closed);

    const value = Closed.init(2, 5);

    try std.testing.expectEqual(true, value.contains(2));
    try std.testing.expectEqual(true, value.contains(5));
    try std.testing.expectEqual(false, value.contains(6));
}

test "half-open interval excludes its end" {
    const HalfOpen = Type(u32, .half_open);

    const value = HalfOpen.init(2, 5);

    try std.testing.expectEqual(true, value.contains(2));
    try std.testing.expectEqual(false, value.contains(5));
}

test "strict containment rejects only an identical interval" {
    const HalfOpen = Type(u32, .half_open);

    const outer = HalfOpen.init(2, 8);

    try std.testing.expectEqual(true, outer.strictlyContains(HalfOpen.init(2, 5)));
    try std.testing.expectEqual(true, outer.strictlyContains(HalfOpen.init(4, 8)));
    try std.testing.expectEqual(false, outer.strictlyContains(outer));
    try std.testing.expectEqual(false, outer.strictlyContains(HalfOpen.init(1, 5)));
}

test "interval end ordering follows its boundary semantics" {
    const Closed = Type(u32, .closed);
    const HalfOpen = Type(u32, .half_open);

    try std.testing.expectEqual(false, Closed.init(0, 2).endsBefore(Closed.init(2, 4)));
    try std.testing.expectEqual(true, HalfOpen.init(0, 2).endsBefore(HalfOpen.init(2, 4)));
}
